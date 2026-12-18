import 'package:app_tai_xe/screens/driver_arrived_zone_screen.dart';
import 'package:app_tai_xe/screens/driver_community_screen.dart';
import 'package:app_tai_xe/screens/driver_feedback_screen.dart';
import 'package:app_tai_xe/screens/driver_income_screen.dart';
import 'package:app_tai_xe/screens/driver_payslip_screen.dart';
import 'package:app_tai_xe/screens/driver_waiting_delivery_screen.dart';
import 'package:app_tai_xe/screens/driver_weigh_slip_confirm_screen.dart';
import 'package:app_tai_xe/screens/slip_capture_screen.dart';
import 'package:app_tai_xe/services/app_state.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

Widget _wrapMobile360({
  required Widget child,
  AppState? appState,
  double textScale = 1.3,
}) {
  final app = MaterialApp(
    builder: (context, inner) => MediaQuery(
      data: MediaQuery.of(
        context,
      ).copyWith(textScaler: TextScaler.linear(textScale)),
      child: inner!,
    ),
    home: child,
  );
  if (appState == null) return app;
  return ChangeNotifierProvider<AppState>.value(value: appState, child: app);
}

void main() {
  group('Đầy đủ toàn bộ màn hình Mobile Tài xế (02, 03, 04, 05, 08, 09, 10, 11)', () {
    testWidgets(
      'Màn 02 (Chụp phiếu cân) & Màn 03 (Đã nhận phiếu cân) không tràn ở 360x640 phóng chữ 1.3x',
      (WidgetTester tester) async {
        SharedPreferences.setMockInitialValues({});
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final appState = AppState()..selectedPlate = '51C-123.45';
        addTearDown(appState.dispose);

        // Màn 02: Chụp phiếu cân
        await tester.pumpWidget(
          _wrapMobile360(
            appState: appState,
            child: const SlipCaptureScreen(
              slipType: 'weigh_slip',
              orderId: 901,
              orderCode: 'SM-901',
              vehiclePlate: '51C-123.45',
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(tester.takeException(), isNull);
        expect(find.text('Bước 2/4 • Camera trong app'), findsOneWidget);
        expect(find.text('Chụp phiếu cân'), findsOneWidget);

        // Màn 03: Đã nhận phiếu cân
        bool continued = false;
        bool retaken = false;
        await tester.pumpWidget(
          _wrapMobile360(
            appState: appState,
            child: DriverWeighSlipConfirmScreen(
              tonnage: 34.52,
              vehiclePlate: '51C-123.45',
              productName: 'Xi măng xá PCB40',
              weighTimeLabel: '08:31 • 13/12',
              slipCode: '004721',
              onContinue: () => continued = true,
              onRetake: () => retaken = true,
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('Đã nhận phiếu cân'), findsOneWidget);
        expect(find.text('34,52 tấn'), findsOneWidget);
        expect(find.text('51C-123.45'), findsOneWidget);
        expect(find.text('004721'), findsOneWidget);

        await tester.ensureVisible(
          find.byKey(const ValueKey('weigh_confirm_continue_btn')),
        );
        await tester.tap(
          find.byKey(const ValueKey('weigh_confirm_continue_btn')),
        );
        await tester.pump();
        expect(continued, isTrue);

        await tester.ensureVisible(
          find.byKey(const ValueKey('weigh_confirm_retake_btn')),
        );
        await tester.tap(
          find.byKey(const ValueKey('weigh_confirm_retake_btn')),
        );
        await tester.pump();
        expect(retaken, isTrue);
      },
    );

    testWidgets(
      'Màn 04 (Xe vào vùng khách) & Màn 05 (Đang chờ giao) không tràn và báo đang hoàn thiện trên nút chưa có backend',
      (WidgetTester tester) async {
        SharedPreferences.setMockInitialValues({});
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final appState = AppState()..selectedPlate = '51C-123.45';
        addTearDown(appState.dispose);

        // Màn 04: Xe vào vùng khách
        await tester.pumpWidget(
          _wrapMobile360(
            appState: appState,
            child: const DriverArrivedZoneScreen(arrivedTimeLabel: '10:47'),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('Xe đã đến khách'), findsOneWidget);
        expect(find.text('VNCN – Mỹ An, Cao Lãnh'), findsOneWidget);
        expect(find.text('06:00 – 22:00'), findsOneWidget);

        await tester.ensureVisible(
          find.byKey(const ValueKey('arrived_not_there_btn')),
        );
        await tester.tap(find.byKey(const ValueKey('arrived_not_there_btn')));
        await tester.pump();
        expect(find.textContaining('Chức năng này đang hoàn thiện'), findsOneWidget);

        // Màn 05: Đang chờ giao
        await tester.pumpWidget(
          _wrapMobile360(
            appState: appState,
            child: const DriverWaitingDeliveryScreen(
              arrivedTimeLabel: '10:47',
              waitedDurationLabel: '1:12',
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('Quá 1 giờ'), findsOneWidget);
        expect(find.text('1:12'), findsOneWidget);
        expect(find.text('Silo đầy'), findsOneWidget);
        expect(find.text('Khác: ghi âm 10 giây'), findsOneWidget);

        await tester.ensureVisible(find.byKey(const ValueKey('waiting_reason_7')));
        await tester.tap(find.byKey(const ValueKey('waiting_reason_7')));
        await tester.pump();
        expect(find.textContaining('Chức năng này đang hoàn thiện'), findsOneWidget);
      },
    );

    testWidgets(
      'Màn 08 (Thu nhập) -> Màn 09 (Phiếu lương) -> Màn 11 (Tâm sự góp ý) và Màn 10 (Góc anh em) không tràn ở 360x640 phóng chữ 1.3x',
      (WidgetTester tester) async {
        SharedPreferences.setMockInitialValues({});
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final appState = AppState()..selectedPlate = '51C-123.45';
        addTearDown(appState.dispose);

        // Màn 08: Thu nhập trong tháng
        await tester.pumpWidget(
          _wrapMobile360(
            appState: appState,
            child: const DriverIncomeScreen(),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('Thu nhập'), findsOneWidget);
        expect(find.text('Dầu tháng này'), findsOneWidget);
        expect(find.text('Dư 45 lít'), findsOneWidget);
        expect(find.text('Chưa tính'), findsOneWidget);

        await tester.ensureVisible(find.byKey(const ValueKey('income_supplement_btn')));
        await tester.tap(find.byKey(const ValueKey('income_supplement_btn')));
        await tester.pump();
        expect(find.textContaining('Chức năng này đang hoàn thiện'), findsOneWidget);
        ScaffoldMessenger.of(tester.element(find.byType(Scaffold).last)).clearSnackBars();
        await tester.pumpAndSettle();

        // Mở Màn 09: Phiếu lương tháng
        await tester.ensureVisible(find.byKey(const ValueKey('income_open_payslip_btn')));
        await tester.tap(find.byKey(const ValueKey('income_open_payslip_btn')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('35.360.000 đ'), findsOneWidget);
        expect(find.text('Cộng'), findsOneWidget);
        expect(find.text('Trừ'), findsOneWidget);

        await tester.ensureVisible(find.byKey(const ValueKey('payslip_agree_btn')));
        await tester.tap(find.byKey(const ValueKey('payslip_agree_btn')));
        await tester.pump();
        expect(find.textContaining('Chức năng này đang hoàn thiện'), findsOneWidget);
        ScaffoldMessenger.of(tester.element(find.byType(Scaffold).last)).clearSnackBars();
        await tester.pumpAndSettle();

        // Mở Màn 11 từ Phiếu lương ("Có ý kiến: gửi góp ý")
        await tester.ensureVisible(find.byKey(const ValueKey('payslip_feedback_btn')));
        await tester.tap(find.byKey(const ValueKey('payslip_feedback_btn')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('Tâm sự, góp ý'), findsOneWidget);
        expect(find.text('Giữ để nói'), findsOneWidget);
        expect(find.text('Gửi không ghi tên'), findsOneWidget);

        await tester.ensureVisible(find.byKey(const ValueKey('feedback_submit_btn')));
        await tester.tap(find.byKey(const ValueKey('feedback_submit_btn')));
        await tester.pump();
        expect(find.textContaining('Chức năng này đang hoàn thiện'), findsOneWidget);
      },
    );

    testWidgets(
      'Màn 10 (Góc anh em) -> Màn 11 (Tâm sự góp ý) không tràn ở 360x640 phóng chữ 1.3x',
      (WidgetTester tester) async {
        SharedPreferences.setMockInitialValues({});
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final appState = AppState()..selectedPlate = '51C-123.45';
        addTearDown(appState.dispose);

        await tester.pumpWidget(
          _wrapMobile360(
            appState: appState,
            child: const DriverCommunityScreen(),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('Góc anh em'), findsOneWidget);
        expect(find.text('Phúc lợi của tôi'), findsOneWidget);
        expect(find.text('Tháng này đạt chuẩn'), findsOneWidget);
        expect(find.text('Tâm sự, góp ý'), findsOneWidget);
        expect(find.text('Tin tức, sinh hoạt'), findsOneWidget);
        expect(find.text('Xin nghỉ'), findsOneWidget);
        expect(find.text('Khảo sát'), findsOneWidget);

        await tester.ensureVisible(find.byKey(const ValueKey('community_survey_tile')));
        await tester.tap(find.byKey(const ValueKey('community_survey_tile')));
        await tester.pump();
        expect(find.textContaining('Chức năng này đang hoàn thiện'), findsOneWidget);
        ScaffoldMessenger.of(tester.element(find.byType(Scaffold).last)).clearSnackBars();
        await tester.pumpAndSettle();

        // Bấm Tâm sự, góp ý trong Góc anh em -> mở Màn 11
        await tester.ensureVisible(find.byKey(const ValueKey('community_feedback_tile')));
        await tester.tap(find.byKey(const ValueKey('community_feedback_tile')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.byType(DriverFeedbackScreen), findsOneWidget);
        expect(find.byType(DriverPayslipScreen), findsNothing);
      },
    );
  });
}
