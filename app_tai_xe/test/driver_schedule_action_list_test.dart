import 'package:app_tai_xe/models/breakdown_model.dart';
import 'package:app_tai_xe/screens/driver_schedule_screen.dart';
import 'package:app_tai_xe/services/app_state.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets(
    '3 mục Báo hỏng, Báo nghỉ, Đổ dầu là list items 1 cột full width nằm dưới block Kiểm tra xe đầu ngày',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final appState = AppState();
      appState.selectedPlate = '50H-449.66';

      await tester.pumpWidget(
        ChangeNotifierProvider<AppState>.value(
          value: appState,
          child: const MaterialApp(
            home: DriverScheduleScreen(),
          ),
        ),
      );

      // Cho _loadDriverData() kết thúc trong môi trường test (HTTP 400 tức thì) để ẩn CenterLoadingOverlay
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));

      // Không còn thanh 3 nút ở bottomNavigationBar
      final scaffold = tester.widget<Scaffold>(find.byType(Scaffold));
      expect(scaffold.bottomNavigationBar, isNull);

      // Block Kiểm tra xe đầu ngày hiển thị phía trên
      final inspectionTitle = find.text('Kiểm Tra Xe Đầu Ngày (5 Ảnh Bắt Buộc)');
      expect(inspectionTitle, findsOneWidget);
      final inspectionCard = find.ancestor(
        of: inspectionTitle,
        matching: find.byType(Card),
      );
      expect(inspectionCard, findsOneWidget);

      // 3 list items hành động hiển thị đầy đủ
      final breakdownItem = find.byKey(const ValueKey('driver_action_breakdown'));
      final restItem = find.byKey(const ValueKey('driver_action_rest'));
      final fuelItem = find.byKey(const ValueKey('driver_action_fuel'));

      expect(breakdownItem, findsOneWidget);
      expect(restItem, findsOneWidget);
      expect(fuelItem, findsOneWidget);

      expect(find.text('Báo hỏng'), findsOneWidget);
      expect(find.text('Báo nghỉ'), findsOneWidget);
      expect(find.text('Đổ dầu'), findsOneWidget);

      // Kiểm tra bố cục 1 cột full width nằm dưới block Kiểm tra xe đầu ngày: Đổ dầu trên Báo hỏng và Báo nghỉ
      final inspectionRect = tester.getRect(inspectionCard);
      final fuelRect = tester.getRect(fuelItem);
      final breakdownRect = tester.getRect(breakdownItem);
      final restRect = tester.getRect(restItem);

      expect(fuelRect.top, greaterThanOrEqualTo(inspectionRect.bottom));
      expect(breakdownRect.top, greaterThanOrEqualTo(fuelRect.bottom));
      expect(restRect.top, greaterThanOrEqualTo(breakdownRect.bottom));

      // Cùng mép trái và cùng bề rộng full width với block Kiểm tra xe đầu ngày
      expect(breakdownRect.left, closeTo(inspectionRect.left, 0.5));
      expect(restRect.left, closeTo(inspectionRect.left, 0.5));
      expect(fuelRect.left, closeTo(inspectionRect.left, 0.5));

      expect(breakdownRect.width, closeTo(inspectionRect.width, 0.5));
      expect(restRect.width, closeTo(inspectionRect.width, 0.5));
      expect(fuelRect.width, closeTo(inspectionRect.width, 0.5));

      // Khi bấm vào mục Báo nghỉ, mở hộp thoại chọn ngày nghỉ và ngày làm việc lại (chờ duyệt)
      await tester.tap(restItem);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Gửi yêu cầu Báo nghỉ'), findsWidgets);
      expect(find.byKey(const ValueKey('rest_start_date_picker')), findsOneWidget);
      expect(find.byKey(const ValueKey('rest_return_date_picker')), findsOneWidget);
      expect(find.byKey(const ValueKey('rest_submit_button')), findsOneWidget);
      expect(
        find.textContaining('Điều phối hoặc Quản lý đồng ý duyệt'),
        findsOneWidget,
      );
      await tester.tap(find.text('Đóng'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      // Khi xe báo hỏng, mục 1 đổi sang Chạy lại
      appState.addBreakdownReport(
        BreakdownCategory.tire,
        '',
        'Nổ lốp sau',
      );
      await tester.pump();
      expect(find.text('Chạy lại'), findsOneWidget);
      expect(find.text('Báo hỏng'), findsNothing);

      // Hủy widget để dispose() dọn _gpsRefreshTimer sạch sẽ
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
