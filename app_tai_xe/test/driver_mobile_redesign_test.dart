import 'package:app_tai_xe/screens/camera_inspection_screen.dart';
import 'package:app_tai_xe/screens/driver_fuel_history_screen.dart';
import 'package:app_tai_xe/screens/driver_fuel_screen.dart';
import 'package:app_tai_xe/screens/driver_inspection_history_screen.dart';
import 'package:app_tai_xe/screens/driver_orders_screen.dart';
import 'package:app_tai_xe/screens/driver_schedule_screen.dart';
import 'package:app_tai_xe/screens/main_navigation_screen.dart';
import 'package:app_tai_xe/services/app_state.dart';
import 'package:app_tai_xe/theme/driver_mobile_theme.dart';
import 'package:app_tai_xe/widgets/driver_mobile_components.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

Widget _wrap360Scaled({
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
  testWidgets(
    'Bộ widget dùng chung Tài xế hiển thị đúng màu Navy/Cam, cao >= 64px và không tràn ở 360x640 phóng chữ 1.3x',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      bool tapped = false;
      await tester.pumpWidget(
        _wrap360Scaled(
          child: Theme(
            data: DriverMobileTheme.apply(ThemeData.light(useMaterial3: true)),
            child: Scaffold(
              body: Column(
                children: [
                  const DriverHomeHeader(
                    driverName: 'Phạm Văn Lộc',
                    plateNumber: '51C-123.45',
                    syncText: 'Đã gửi hết',
                  ),
                  Expanded(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          const DriverTripStepper(
                            completedSteps: 1,
                            stepTimeLabels: ['07:42', null, null, null],
                          ),
                          const SizedBox(height: 14),
                          DriverPrimaryActionButton(
                            key: const ValueKey('primary_cta_btn'),
                            label: 'Rời trạm cân: chụp phiếu',
                            subtitle: 'Chụp Phiếu cân trực tiếp bằng camera',
                            icon: Icons.camera_alt_rounded,
                            onTap: () => tapped = true,
                          ),
                          const SizedBox(height: 10),
                          DriverSecondaryButton(
                            label: 'Chụp lại',
                            icon: Icons.refresh_rounded,
                            onTap: () {},
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('Phạm Văn Lộc'), findsOneWidget);
      expect(find.text('51C-123.45'), findsOneWidget);
      expect(find.text('Đang làm'), findsOneWidget);

      final ctaFinder = find.byKey(const ValueKey('primary_cta_btn'));
      expect(tester.getRect(ctaFinder).height, greaterThanOrEqualTo(64.0));
      final material = tester.widget<Material>(
        find.descendant(of: ctaFinder, matching: find.byType(Material)).first,
      );
      expect(material.color, DriverColors.orange);

      await tester.tap(ctaFinder);
      expect(tapped, isTrue);
    },
  );

  testWidgets(
    'DriverScheduleScreen chuẩn ảnh 01_trang_chinh không tràn bố cục ở 360x640 phóng chữ 1.3x',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final appState = AppState()
        ..currentUsername = 'taixe_loc'
        ..currentFullName = 'Phạm Văn Lộc'
        ..userRoles = ['driver']
        ..selectedPlate = '51C-123.45'
        ..isInspectionCompleted = false
        ..isApprovedByDispatcher = false;

      await tester.pumpWidget(
        _wrap360Scaled(appState: appState, child: const DriverScheduleScreen()),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('driver_home_navy_header')), findsOneWidget);
      expect(find.text('Phạm Văn Lộc'), findsOneWidget);
      expect(find.text('51C-123.45'), findsOneWidget);
      expect(find.text('Chụp 8 ảnh tuần này'), findsOneWidget);
      expect(
        find.text('Còn ${AppState.daysRemainingInInspectionCycle()} ngày'),
        findsOneWidget,
      );
      expect(find.text('Chưa chụp'), findsNothing);

      // Chuyển sang trạng thái đã duyệt + có chuyến đang chạy
      appState.isInspectionCompleted = true;
      appState.isApprovedByDispatcher = true;
      appState.syncAssignedTripFromOrder({
        'id': 901,
        'order_code': 'SM-2026-0091',
        'delivery_address': 'VNCN - Mỹ An, Cao Lãnh, Đồng Tháp',
        'product_name': 'Xi măng xá PCB40',
        'pickup_location_name': 'Nhà máy Hà Tiên',
        'delivery_lat': 10.45,
        'delivery_lng': 105.63,
        'pump_slip_before_photo_url': '/uploads/orders/b1.jpg',
        'pump_slip_before_odo_km': 125480,
      });
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(find.byType(DriverTripStepper), findsOneWidget);
      final step2Btn = find.byKey(const ValueKey('driver_delivery_step_2'));
      expect(step2Btn, findsOneWidget);
      expect(tester.getRect(step2Btn).height, greaterThanOrEqualTo(64.0));

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'Màn Đổ dầu (07a QR & 07b khóa) và Rà soát xe 8 ảnh (06) không tràn ở 360x640 phóng chữ 1.3x',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final appState = AppState()
        ..currentUsername = 'taixe_loc'
        ..currentFullName = 'Phạm Văn Lộc'
        ..userRoles = ['driver']
        ..selectedPlate = '51C-123.45'
        ..isInspectionCompleted = false
        ..isApprovedByDispatcher = false;

      // 1. 07b_do_dau_bi_khoa
      await tester.pumpWidget(
        _wrap360Scaled(
          appState: appState,
          child: DriverFuelScreen(
            activeFuelRequest: null,
            latestFuelRequest: null,
            onRefreshFuelData: () async => null,
            onProposeFuel: ({existingRequest}) async {},
            onCompleteFuel: (_) async => true,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('Mã đổ dầu đang khóa'), findsOneWidget);
      expect(find.text('Chụp 8 ảnh để mở mã'), findsOneWidget);

      // 2. 07a_do_dau_ma_qr
      appState.isInspectionCompleted = true;
      appState.isApprovedByDispatcher = true;
      await tester.pumpWidget(
        _wrap360Scaled(
          appState: appState,
          child: DriverFuelScreen(
            activeFuelRequest: {
              'status': 'approved',
              'plate_number': '51C-123.45',
              'resolved_gas_station_name': 'Petrolimex',
              'qr_visible': false,
              'active_qr_image_url': '',
            },
            latestFuelRequest: null,
            onRefreshFuelData: () async => null,
            onProposeFuel: ({existingRequest}) async {},
            onCompleteFuel: (_) async => true,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('Mã đổ dầu đang hoạt động'), findsOneWidget);
      expect(find.text('51C-123.45'), findsOneWidget);

      // 3. 06_ra_soat_xe (lưới 8 góc chụp)
      await tester.pumpWidget(
        _wrap360Scaled(
          appState: appState,
          child: const CameraInspectionScreen(),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(tester.takeException(), isNull);
      expect(
        find.byKey(const Key('driver_inspection_checklist_view')),
        findsOneWidget,
      );
      expect(find.text('Rà soát xe (8 ảnh)'), findsOneWidget);
      expect(find.text('1. Đầu xe'), findsOneWidget);
      // Cuộn xuống để xem các mục phía dưới trên màn hình nhỏ 360x640 phóng chữ 1.3x
      await tester.scrollUntilVisible(
        find.text('8. Táp-lô (ODO)'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text('8. Táp-lô (ODO)'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    '3 màn lịch sử Tài xế (Hình chụp xe, Đơn hàng, Đổ dầu) không tràn ở 360x640 phóng chữ 1.3x',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final appState = AppState()
        ..currentUserId = 10
        ..currentUsername = 'taixe_loc'
        ..currentFullName = 'Phạm Văn Lộc'
        ..userRoles = ['driver']
        ..selectedPlate = '51C-123.45';

      // 1. Hình chụp xe
      await tester.pumpWidget(
        _wrap360Scaled(
          appState: appState,
          child: DriverInspectionHistoryScreen(
            fetchInspectionsOverride: ({plateNumber, date}) async => [
              {
                'id': 1,
                'check_date': '2026-12-14',
                'completed_at': '2026-12-14T08:30:00+07:00',
                'plate_number': '51C-123.45',
                'driver_id': 10,
                'driver_username': 'taixe_loc',
                'km_confirmed': 125480,
                'flag_status': 'approved',
                'flag_reason': '',
              },
              {
                'id': 2,
                'check_date': '2026-12-07',
                'completed_at': '2026-12-07T08:15:00+07:00',
                'plate_number': '51C-123.45',
                'driver_id': 10,
                'driver_username': 'taixe_loc',
                'km_confirmed': 124900,
                'flag_status': 'rejected',
                'flag_reason': 'Ảnh táp-lô bị mờ',
              },
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('Đã Phê Duyệt'), findsOneWidget);

      // 2. Đơn hàng vận chuyển
      await tester.pumpWidget(
        _wrap360Scaled(
          appState: appState,
          child: const Scaffold(body: DriverOrdersScreen()),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);
      expect(find.textContaining('Tất cả'), findsOneWidget);

      // 3. Lịch sử đổ dầu
      await tester.pumpWidget(
        _wrap360Scaled(
          appState: appState,
          child: const Scaffold(body: DriverFuelHistoryScreen()),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);
      expect(find.textContaining('Đang xử lý'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'MainNavigationScreen Mobile Tài xế dùng duy nhất 1 DriverHomeHeader Navy (không trùng header đôi)',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final driverState = AppState()
        ..currentUsername = 'taixe_loc'
        ..currentFullName = 'Phạm Văn Lộc'
        ..userRoles = ['driver']
        ..selectedPlate = '51C-123.45';

      await tester.pumpWidget(
        _wrap360Scaled(
          appState: driverState,
          textScale: 1.0,
          child: const MainNavigationScreen(),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(tester.takeException(), isNull);
      // Đúng duy nhất 1 DriverHomeHeader Navy (không còn AppBar cũ chồng lên)
      expect(find.byKey(const Key('driver_home_navy_header')), findsOneWidget);
      expect(find.byType(AppBar), findsNothing);
      expect(find.text('Phạm Văn Lộc'), findsOneWidget);
      expect(find.text('51C-123.45'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'Khóa chặt Đổ dầu và Nhận đơn hàng khi xe đang chờ Điều phối duyệt 8 ảnh',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final pendingState = AppState()
        ..currentUsername = 'taixe_loc'
        ..currentFullName = 'Phạm Văn Lộc'
        ..userRoles = ['driver']
        ..selectedPlate = '51C-123.45'
        ..isInspectionCompleted = true
        ..isApprovedByDispatcher = false;

      await tester.pumpWidget(
        _wrap360Scaled(
          appState: pendingState,
          textScale: 1.0,
          child: const DriverScheduleScreen(),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      pendingState.completeDailyInspection(
        photos: const [],
        ocrKm: 125000,
        confirmedKm: 125000,
        isKmFlagged: false,
      );
      await tester.pump();

      // Trang chính khóa rõ thẻ Đổ dầu (còn Thu nhập cá nhân vẫn xem bình thường)
      expect(find.text('Khóa • Chờ duyệt 8 ảnh'), findsOneWidget);
      expect(find.byKey(const ValueKey('driver_action_income')), findsOneWidget);

      // Khi đã gửi đủ 8 ảnh (đang chờ duyệt): nút chụp bị vô hiệu hóa, không active nút chụp lại
      expect(find.text('Xem / Chụp lại 8 ảnh tuần'), findsNothing);
      final heroBtn = find.byKey(const ValueKey('driver_inspection_hero_cta'));
      expect(heroBtn, findsOneWidget);
      final heroInkWell = tester.widget<InkWell>(
        find.descendant(of: heroBtn, matching: find.byType(InkWell)),
      );
      expect(heroInkWell.onTap, isNull);

      final inspTile = find.byKey(const ValueKey('driver_action_inspection'));
      final inspInkWellPending = tester.widget<InkWell>(
        find.descendant(of: inspTile, matching: find.byType(InkWell)),
      );
      expect(inspInkWellPending.onTap, isNull);

      // Khi đã được Điều phối duyệt 8 ảnh: thẻ Rà soát xe vẫn khóa (không cho chụp lại)
      pendingState.isApprovedByDispatcher = true;
      pendingState.isInspectionRetakeRequired = false;
      pendingState.notifyListeners();
      await tester.pump();
      final inspInkWellApproved = tester.widget<InkWell>(
        find.descendant(of: inspTile, matching: find.byType(InkWell)),
      );
      expect(inspInkWellApproved.onTap, isNull);

      // Chỉ khi Điều phối Yêu cầu chụp lại mới active lại nút chụp
      pendingState.isApprovedByDispatcher = false;
      pendingState.isInspectionCompleted = false;
      pendingState.isInspectionRetakeRequired = true;
      pendingState.inspectionRejectionReason = 'Ảnh táp-lô bị mờ';
      pendingState.notifyListeners();
      await tester.pump();
      expect(find.text('Chụp lại 8 ảnh tuần này'), findsOneWidget);
      final retakeInkWell = tester.widget<InkWell>(
        find.descendant(of: heroBtn, matching: find.byType(InkWell)),
      );
      expect(retakeInkWell.onTap, isNotNull);
      final inspInkWellRetake = tester.widget<InkWell>(
        find.descendant(of: inspTile, matching: find.byType(InkWell)),
      );
      expect(inspInkWellRetake.onTap, isNotNull);

      // Màn Đổ dầu luôn khóa hoàn toàn khi đang chờ duyệt (không có nút Gửi đề xuất & không có nút Chụp lại 8 ảnh)
      pendingState.completeDailyInspection(
        photos: const [],
        ocrKm: 125000,
        confirmedKm: 125000,
        isKmFlagged: false,
      );
      await tester.pumpWidget(
        _wrap360Scaled(
          appState: pendingState,
          textScale: 1.0,
          child: DriverFuelScreen(
            activeFuelRequest: {
              'status': 'approved',
              'plate_number': '51C-123.45',
              'resolved_gas_station_name': 'Petrolimex',
              'qr_visible': true,
              'active_qr_image_url': '/qr.png',
            },
            latestFuelRequest: null,
            onRefreshFuelData: () async => null,
            onProposeFuel: ({existingRequest}) async {},
            onCompleteFuel: (_) async => true,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Mã đổ dầu đang khóa'), findsOneWidget);
      expect(find.text('Mã đổ dầu đang hoạt động'), findsNothing);
      expect(find.text('Gửi đề xuất đổ dầu (Chụp Taplo)'), findsNothing);
      expect(find.text('Xem / Chụp lại 8 ảnh'), findsNothing);
      expect(find.text('Kiểm tra trạng thái duyệt'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
