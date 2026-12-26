import 'package:app_tai_xe/screens/driver_schedule_screen.dart';
import 'package:app_tai_xe/services/app_state.dart';
import 'package:app_tai_xe/services/offline_delivery_queue_service.dart';
import 'package:app_tai_xe/widgets/center_loading_overlay.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test(
    'AppState constructor không tự kích hoạt initQuanLyXeData khi vừa mở app',
    () {
      final state = AppState();
      addTearDown(state.dispose);
      expect(state.isLoadingGps, isFalse);
      expect(state.isLoadingFleetGps, isFalse);
      expect(state.hasCachedDriverSnapshot, isFalse);
    },
  );

  testWidgets(
    'DriverScheduleScreen hiển thị dữ liệu cache và tắt loading ngay khi đã có snapshot cục bộ',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final queue = OfflineDeliveryQueueService();
      await queue.saveDriverSnapshot(
        CachedDriverTripSnapshot(
          userKey: 'taixe_cache',
          selectedPlate: '50E-477.23',
          isApprovedByDispatcher: true,
          isInspectionCompleted: true,
          isInspectionRetakeRequired: false,
          inspectionRejectionReason: '',
          activeOrder: {
            'id': 777,
            'order_code': 'SM-CACHE-777',
            'status': 'in_progress',
            'assigned_vehicle_plate': '50E-477.23',
            'delivery_address': 'Trạm bê tông Test',
            'product_name': 'Xi măng PCB40',
          },
          savedAt: DateTime.now(),
        ),
      );

      final state = AppState(offlineDeliveryQueue: queue)
        ..currentUsername = 'taixe_cache'
        ..currentFullName = 'Tài Xế Cache'
        ..userRoles = ['driver'];
      addTearDown(state.dispose);

      await tester.pumpWidget(
        ChangeNotifierProvider<AppState>.value(
          value: state,
          child: const MaterialApp(home: DriverScheduleScreen()),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(state.hasCachedDriverSnapshot, isTrue);
      expect(state.selectedPlate, '50E-477.23');
      final overlay = tester.widget<CenterLoadingOverlay>(
        find.byType(CenterLoadingOverlay),
      );
      expect(overlay.isLoading, isFalse);
      expect(find.text('Trạm bê tông Test'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
