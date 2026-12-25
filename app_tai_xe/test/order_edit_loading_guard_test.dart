import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:app_tai_xe/models/quanlyxe_model.dart';
import 'package:app_tai_xe/screens/dispatch_supervisor_screen.dart';
import 'package:app_tai_xe/services/app_state.dart';

AppState _makeAdminState() {
  return AppState()
    ..currentUsername = 'admin'
    ..currentFullName = 'Quản trị viên'
    ..userRoles = ['admin'];
}

List<Map<String, dynamic>> _sampleOrders() => [
  {
    'id': 701,
    'order_code': 'TN26125039',
    'customer_code': '',
    'product_name': 'Xi măng rời',
    'cargo_weight_tons': 60.0,
    'pickup_address': 'Cẩm Phả',
    'delivery_address': 'CT Trung Lương - Mỹ Thuận',
    'assigned_vehicle_plate': '50F-212.22',
    'driver_name': 'Chưa gán tài xế',
    'transport_type': 'RENTAL',
    'status': 'assigned',
    'note': 'Giao giờ hành chính',
    'created_at': '2026-12-25T02:00:00Z',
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
    DispatchSupervisorScreen.debugLoadOrderEditCatalogHandler = null;
    DispatchSupervisorScreen.debugLoadOrderCreateDataHandler = null;
    DispatchSupervisorScreen.debugUpdateOrderHandler = null;
  });

  testWidgets(
    'Bấm nút Sửa hiện loading ngay và chặn bấm lặp mở nhiều dialog',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1440, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      int loadCallCount = 0;
      Completer<
        (
          List<Map<String, dynamic>>,
          List<Map<String, dynamic>>,
          List<Map<String, dynamic>>,
        )
      >
      pendingLoad = Completer();

      DispatchSupervisorScreen.debugLoadOrderEditCatalogHandler = () {
        loadCallCount++;
        return pendingLoad.future;
      };

      await tester.pumpWidget(
        ChangeNotifierProvider<AppState>.value(
          value: _makeAdminState(),
          child: const MaterialApp(
            home: Scaffold(body: DispatchSupervisorScreen(activeTab: 1)),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final editButtonFinder = find.byKey(const ValueKey('order_edit_button_701'));
      expect(editButtonFinder, findsOneWidget);

      // Bấm lần 1 -> loading hiện ngay.
      await tester.tap(editButtonFinder);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('Đang tải thông tin đơn hàng...'), findsOneWidget);
      expect(loadCallCount, 1);

      // Bấm lặp thêm 2 lần khi đang loading (cả qua tap lẫn callback onPressed).
      await tester.tap(editButtonFinder, warnIfMissed: false);
      final buttonWidget = tester.widget<OutlinedButton>(editButtonFinder);
      buttonWidget.onPressed?.call();
      buttonWidget.onPressed?.call();
      await tester.pump();
      expect(loadCallCount, 1);

      // Hoàn tất tải dữ liệu -> loading tắt, chỉ đúng 1 dialog Sửa mở ra.
      pendingLoad.complete((
        <Map<String, dynamic>>[],
        <Map<String, dynamic>>[],
        <Map<String, dynamic>>[],
      ));
      await tester.pumpAndSettle();
      expect(find.text('Đang tải thông tin đơn hàng...'), findsNothing);
      expect(find.text('Sửa đơn hàng: TN26125039'), findsOneWidget);
      expect(find.byType(AlertDialog), findsOneWidget);
      final noteFieldFinder = find.byKey(
        const ValueKey('order_edit_note_field'),
      );
      expect(noteFieldFinder, findsOneWidget);
      expect(
        tester.widget<TextField>(noteFieldFinder).controller?.text,
        'Giao giờ hành chính',
      );

      // Đóng dialog và mở lại để xác nhận cờ guard được giải phóng.
      await tester.tap(find.text('Hủy'));
      await tester.pumpAndSettle();
      expect(find.text('Sửa đơn hàng: TN26125039'), findsNothing);

      pendingLoad = Completer();
      await tester.tap(editButtonFinder);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(loadCallCount, 2);
      expect(find.text('Đang tải thông tin đơn hàng...'), findsOneWidget);

      // Giả lập lỗi mạng -> tắt loading, hiện lỗi, giải phóng guard.
      pendingLoad.completeError(Exception('timeout'));
      await tester.pumpAndSettle();
      expect(find.text('Đang tải thông tin đơn hàng...'), findsNothing);
      expect(
        find.textContaining('Không thể tải dữ liệu chỉnh sửa đơn hàng'),
        findsOneWidget,
      );

      pendingLoad = Completer();
      await tester.tap(editButtonFinder);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(loadCallCount, 3);
      pendingLoad.complete((
        <Map<String, dynamic>>[],
        <Map<String, dynamic>>[],
        <Map<String, dynamic>>[],
      ));
      await tester.pumpAndSettle();
      expect(find.text('Sửa đơn hàng: TN26125039'), findsOneWidget);

      await tester.tap(find.text('Hủy'));
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'Bấm nút Tạo đơn hàng hiện loading ngay và chặn bấm lặp mở nhiều dialog',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1440, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      int loadCallCount = 0;
      Completer<
        (
          List<Map<String, dynamic>>,
          List<Map<String, dynamic>>,
          List<Map<String, dynamic>>,
          Map<String, QuanLyXeStatus>,
          List<dynamic>,
        )
      >
      pendingLoad = Completer();

      DispatchSupervisorScreen.debugLoadOrderCreateDataHandler = () {
        loadCallCount++;
        return pendingLoad.future;
      };

      await tester.pumpWidget(
        ChangeNotifierProvider<AppState>.value(
          value: _makeAdminState(),
          child: const MaterialApp(
            home: Scaffold(body: DispatchSupervisorScreen(activeTab: 1)),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final createButtonFinder = find.byKey(
        const ValueKey('order_create_button'),
      );
      expect(createButtonFinder, findsOneWidget);

      await tester.tap(createButtonFinder);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('Đang tải dữ liệu tạo đơn hàng...'), findsOneWidget);
      expect(loadCallCount, 1);

      await tester.tap(createButtonFinder, warnIfMissed: false);
      final buttonWidget = tester.widget<ElevatedButton>(createButtonFinder);
      buttonWidget.onPressed?.call();
      buttonWidget.onPressed?.call();
      await tester.pump();
      expect(loadCallCount, 1);

      pendingLoad.complete((
        <Map<String, dynamic>>[],
        <Map<String, dynamic>>[],
        <Map<String, dynamic>>[],
        <String, QuanLyXeStatus>{},
        <dynamic>[],
      ));
      await tester.pumpAndSettle();
      expect(find.text('Đang tải dữ liệu tạo đơn hàng...'), findsNothing);
      expect(find.byType(AlertDialog), findsOneWidget);

      await tester.tap(find.text('Hủy'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);

      // Giả lập lỗi mạng -> tắt loading, hiện lỗi, giải phóng guard.
      pendingLoad = Completer();
      await tester.tap(createButtonFinder);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(loadCallCount, 2);
      pendingLoad.completeError(Exception('timeout'));
      await tester.pumpAndSettle();
      expect(find.text('Đang tải dữ liệu tạo đơn hàng...'), findsNothing);
      expect(
        find.textContaining('Không thể tải dữ liệu tạo đơn hàng'),
        findsOneWidget,
      );

      pendingLoad = Completer();
      await tester.tap(createButtonFinder);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(loadCallCount, 3);
      pendingLoad.complete((
        <Map<String, dynamic>>[],
        <Map<String, dynamic>>[],
        <Map<String, dynamic>>[],
        <String, QuanLyXeStatus>{},
        <dynamic>[],
      ));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);

      await tester.tap(find.text('Hủy'));
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'Đơn waiting chưa có số tấn vẫn lưu được Ghi chú và hiện lỗi inline khi dữ liệu sai',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1440, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      DispatchSupervisorScreen.debugOrdersDataSource = [
        {
          'id': 2200,
          'order_code': 'ZLO-2512-R1172-02',
          'customer_code': '',
          'factory_code': 'ZALO_OA',
          'product_id': 1,
          'product_name': 'Tro bay',
          'cargo_weight_tons': null,
          'pickup_address': 'Chờ cập nhật điểm nhận',
          'delivery_address': 'TÂN VŨ-SAO MAI-LOTTE THỦ THIÊM',
          'assigned_vehicle_plate': '',
          'driver_name': '',
          'transport_type': 'INTERNAL',
          'status': 'waiting',
          'note': null,
          'created_at': '2026-12-25T08:26:00Z',
        },
      ];
      DispatchSupervisorScreen.debugLoadOrderEditCatalogHandler = () async => (
        <Map<String, dynamic>>[],
        <Map<String, dynamic>>[],
        <Map<String, dynamic>>[],
      );
      Map<String, dynamic>? capturedPayload;
      int? capturedOrderId;
      DispatchSupervisorScreen.debugUpdateOrderHandler = (id, payload) async {
        capturedOrderId = id;
        capturedPayload = Map<String, dynamic>.from(payload);
        return {'success': true, 'data': {'id': id, ...payload}};
      };

      await tester.pumpWidget(
        ChangeNotifierProvider<AppState>.value(
          value: _makeAdminState(),
          child: const MaterialApp(
            home: Scaffold(body: DispatchSupervisorScreen(activeTab: 1)),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('order_edit_button_2200')));
      await tester.pumpAndSettle();

      final noteField = find.byKey(const ValueKey('order_edit_note_field'));
      await tester.ensureVisible(noteField);
      await tester.enterText(noteField, '123');
      await tester.tap(find.text('Lưu thay đổi'));
      await tester.pumpAndSettle();

      expect(capturedOrderId, 2200);
      expect(capturedPayload?['note'], '123');
      expect(capturedPayload?.containsKey('cargo_weight_tons'), isFalse);
      expect(find.text('Sửa đơn hàng: ZLO-2512-R1172-02'), findsNothing);
      expect(find.text('Cập nhật đơn hàng thành công!'), findsOneWidget);

      // Mở lại dòng 2200: dù không gọi _loadAllManagementData() (debugOrdersDataSource vẫn note: null),
      // dữ liệu riêng dòng đó đã được cập nhật '123' ngay trong bộ nhớ.
      await tester.tap(find.byKey(const ValueKey('order_edit_button_2200')));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<TextField>(find.byKey(const ValueKey('order_edit_note_field')))
            .controller
            ?.text,
        '123',
      );
      await tester.tap(find.text('Hủy'));
      await tester.pumpAndSettle();
    },
  );
}
