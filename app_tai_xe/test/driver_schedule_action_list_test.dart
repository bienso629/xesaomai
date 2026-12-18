import 'package:app_tai_xe/models/breakdown_model.dart';
import 'package:app_tai_xe/screens/driver_schedule_screen.dart';
import 'package:app_tai_xe/services/app_state.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets(
    'Trang chính Tài xế chuẩn mockup 01_trang_chinh: thẻ Chuyến hôm nay trên cùng, 2 thẻ giữa Đổ dầu/Thu nhập, thẻ ngang Rà soát xe và 2 nút neo đáy Báo hỏng/Góc anh em (Xin nghỉ bên trong)',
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

      // Không dùng bottomNavigationBar
      final scaffold = tester.widget<Scaffold>(find.byType(Scaffold));
      expect(scaffold.bottomNavigationBar, isNull);

      // Các khối chuẩn 01_trang_chinh.png
      final todayCard = find.byKey(const Key('driver_today_trip_card'));
      final fuelTile = find.byKey(const ValueKey('driver_action_fuel'));
      final incomeTile = find.byKey(const ValueKey('driver_action_income'));
      final inspectionTile = find.byKey(
        const ValueKey('driver_action_inspection'),
      );
      final breakdownBtn = find.byKey(
        const ValueKey('driver_action_breakdown'),
      );
      final communityBtn = find.byKey(
        const ValueKey('driver_action_community'),
      );

      expect(todayCard, findsOneWidget);
      expect(fuelTile, findsOneWidget);
      expect(incomeTile, findsOneWidget);
      expect(inspectionTile, findsOneWidget);
      expect(breakdownBtn, findsOneWidget);
      expect(communityBtn, findsOneWidget);

      expect(find.text('Chuyến hôm nay'), findsOneWidget);
      expect(find.text('Đổ dầu'), findsOneWidget);
      expect(find.text('Thu nhập'), findsOneWidget);
      expect(find.text('Rà soát xe'), findsOneWidget);
      expect(find.text('Báo hỏng'), findsOneWidget);
      expect(find.text('Góc anh em'), findsOneWidget);

      // Bố cục: Hero trên -> 2 thẻ giữa cùng hàng (Đổ dầu trái, Thu nhập phải) -> Rà soát xe ngang -> 2 nút đáy cùng hàng (Báo hỏng trái, Góc anh em phải)
      final todayRect = tester.getRect(todayCard);
      final fuelRect = tester.getRect(fuelTile);
      final incomeRect = tester.getRect(incomeTile);
      final inspRect = tester.getRect(inspectionTile);
      final breakdownRect = tester.getRect(breakdownBtn);
      final communityRect = tester.getRect(communityBtn);

      expect(fuelRect.top, greaterThanOrEqualTo(todayRect.bottom));
      expect(incomeRect.top, closeTo(fuelRect.top, 1.0));
      expect(incomeRect.left, greaterThan(fuelRect.right));
      expect(inspRect.top, greaterThanOrEqualTo(fuelRect.bottom));
      expect(breakdownRect.top, greaterThanOrEqualTo(inspRect.bottom));
      expect(communityRect.top, closeTo(breakdownRect.top, 1.0));
      expect(communityRect.left, greaterThan(breakdownRect.right));

      // Bấm Góc anh em -> mở màn 10 -> bấm Xin nghỉ mở hộp thoại Báo nghỉ thật
      await tester.tap(communityBtn);
      await tester.pumpAndSettle();
      expect(find.text('Phúc lợi của tôi'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('community_leave_tile')));
      await tester.pumpAndSettle();
      expect(find.text('Gửi yêu cầu Báo nghỉ'), findsWidgets);
      expect(
        find.byKey(const ValueKey('rest_start_date_picker')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('rest_return_date_picker')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('rest_submit_button')), findsOneWidget);
      await tester.tap(find.text('Đóng'));
      await tester.pumpAndSettle();

      // Khi xe báo hỏng, nút Báo hỏng đổi sang Chạy lại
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
