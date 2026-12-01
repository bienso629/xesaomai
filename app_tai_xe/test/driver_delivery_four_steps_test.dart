import 'package:app_tai_xe/screens/driver_schedule_screen.dart';
import 'package:app_tai_xe/services/app_state.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets(
    'Lịch trình chuyến 4 bước: chỉ hiện nút full-width của bước hiện tại, xong bước trước ẩn đi và mở bước kế tiếp',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(412, 1000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final appState = AppState();
      appState.selectedPlate = '50H-449.66';
      appState.isInspectionCompleted = true;
      appState.isApprovedByDispatcher = true;

      Map<String, dynamic> buildOrder({
        String? b1,
        double? b1Odo,
        String? b2,
        double? b2Ton,
        String? b3,
        double? b3Odo,
        String? b4,
      }) =>
          {
            'id': 450,
            'order_code': '5010654848',
            'delivery_address': 'Công trình Cầu Mỹ Thuận',
            'delivery_lat': 10.75,
            'delivery_lng': 106.75,
            'pump_slip_before_photo_url': b1,
            'pump_slip_before_odo_km': b1Odo,
            'weigh_slip_photo_url': b2,
            'weigh_slip_tonnage': b2Ton,
            'arrival_photo_url': b3,
            'arrival_photo_odo_km': b3Odo,
            'delivery_slip_photo_url': b4,
          };

      appState.syncAssignedTripFromOrder(buildOrder());

      await tester.pumpWidget(
        ChangeNotifierProvider<AppState>.value(
          value: appState,
          child: MaterialApp(
            theme: ThemeData(
              useMaterial3: true,
              elevatedButtonTheme: ElevatedButtonThemeData(
                style: ElevatedButton.styleFrom(
                  minimumSize: const Size(64, 36),
                  fixedSize: const Size.fromHeight(36),
                ),
              ),
            ),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: const TextScaler.linear(1.2),
              ),
              child: child!,
            ),
            home: const DriverScheduleScreen(),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));

      // Re-apply assigned trip after mock HTTP failure in _loadDriverData
      appState.isInspectionCompleted = true;
      appState.isApprovedByDispatcher = true;
      appState.syncAssignedTripFromOrder(buildOrder());
      await tester.pump();

      final scheduleCard = find.ancestor(
        of: find.text('Lịch Trình Chuyến & Mốc Giờ'),
        matching: find.byType(Card),
      );
      final cardDivider = find.descendant(
        of: scheduleCard,
        matching: find.byType(Divider),
      );
      final expectedInnerWidth = tester.getRect(cardDivider.first).width;

      void expectOnlyActiveFullWidthStep(int activeStep, String expectedTitle) {
        for (int i = 1; i <= 4; i++) {
          final f = find.byKey(ValueKey('driver_delivery_step_$i'));
          if (i == activeStep) {
            expect(f, findsOneWidget);
            final inkWell = tester.widget<InkWell>(
              find.descendant(of: f, matching: find.byType(InkWell)),
            );
            expect(inkWell.onTap, isNotNull);
            // Nút dài full width bằng đúng bề rộng nội dung trong thẻ Lịch Trình Chuyến và đủ chiều cao không overflow
            final btnRect = tester.getRect(f);
            expect(btnRect.width, closeTo(expectedInnerWidth, 0.5));
            expect(btnRect.height, greaterThanOrEqualTo(52.0));
          } else {
            expect(f, findsNothing);
          }
        }
        expect(find.text(expectedTitle), findsOneWidget);
      }

      // 0/4: chỉ hiện nút Bước 1 (full width), ẩn B2/B3/B4
      expect(find.text('BƯỚC 0/4'), findsOneWidget);
      expectOnlyActiveFullWidthStep(1, 'B1. Vào nhà máy');
      expect(find.text('Chụp Đồng hồ taplo'), findsOneWidget);

      // 1/4: xong B1 -> ẩn nút B1, chỉ hiện nút B2 (full width)
      appState.syncAssignedTripFromOrder(
        buildOrder(b1: '/uploads/orders/b1.jpg', b1Odo: 125480),
      );
      await tester.pump();
      expect(find.text('BƯỚC 1/4'), findsOneWidget);
      expectOnlyActiveFullWidthStep(2, 'B2. Ra nhà máy');
      expect(find.text('Chụp Phiếu cân'), findsOneWidget);

      // 2/4: xong B2 -> ẩn nút B2, chỉ hiện nút B3 (full width)
      appState.syncAssignedTripFromOrder(
        buildOrder(
          b1: '/uploads/orders/b1.jpg',
          b1Odo: 125480,
          b2: '/uploads/orders/b2.jpg',
          b2Ton: 32.5,
        ),
      );
      await tester.pump();
      expect(find.text('BƯỚC 2/4'), findsOneWidget);
      expectOnlyActiveFullWidthStep(3, 'B3. Đến công trình');
      expect(find.text('Chụp Đồng hồ taplo'), findsOneWidget);

      // 3/4: xong B3 -> ẩn nút B3, chỉ hiện nút B4 (full width)
      appState.syncAssignedTripFromOrder(
        buildOrder(
          b1: '/uploads/orders/b1.jpg',
          b1Odo: 125480,
          b2: '/uploads/orders/b2.jpg',
          b2Ton: 32.5,
          b3: '/uploads/orders/b3.jpg',
          b3Odo: 125620,
        ),
      );
      await tester.pump();
      expect(find.text('BƯỚC 3/4'), findsOneWidget);
      expectOnlyActiveFullWidthStep(4, 'B4. Giao hàng xong');
      expect(find.text('Chụp Biên bản giao hàng'), findsOneWidget);

      // 4/4: xong B4 -> ẩn nút B4, hiển thị thông báo hoàn tất 4/4 bước
      appState.syncAssignedTripFromOrder(
        buildOrder(
          b1: '/uploads/orders/b1.jpg',
          b1Odo: 125480,
          b2: '/uploads/orders/b2.jpg',
          b2Ton: 32.5,
          b3: '/uploads/orders/b3.jpg',
          b3Odo: 125620,
          b4: '/uploads/orders/b4.jpg',
        ),
      );
      await tester.pump();
      expect(find.text('ĐÃ HOÀN THÀNH'), findsOneWidget);
      for (int i = 1; i <= 4; i++) {
        expect(find.byKey(ValueKey('driver_delivery_step_$i')), findsNothing);
      }
      expect(find.textContaining('Đã hoàn thành đủ 4/4 bước'), findsOneWidget);
      expect(find.textContaining('trạng thái Hoàn thành'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
