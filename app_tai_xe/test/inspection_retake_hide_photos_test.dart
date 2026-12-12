import 'package:app_tai_xe/screens/driver_inspection_history_screen.dart';
import 'package:app_tai_xe/screens/vehicle_inspection_screen.dart';
import 'package:app_tai_xe/services/app_state.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

Map<String, dynamic> _sampleInspection({
  required int id,
  required String plate,
  required String flagStatus,
  String flagReason = '',
  int driverId = 10,
  String driverUsername = 'taixe_test',
}) {
  return {
    'id': id,
    'check_date': '2026-12-05',
    'completed_at': '2026-12-05T08:30:00+07:00',
    'plate_number': plate,
    'driver_id': driverId,
    'driver_username': driverUsername,
    'driver_name': 'Tài xế Test',
    'driver_phone': '0909123456',
    'vehicle_type': 'Xe đầu kéo',
    'km_ocr': 12345,
    'km_confirmed': 12345,
    'flag_deviation_km': false,
    'flag_status': flagStatus,
    'flag_reason': flagReason,
    'img_front_underbody': '',
    'img_rear_underbody': '',
    'img_left_side': '',
    'img_right_side': '',
    'img_dashboard': '',
  };
}

void main() {
  testWidgets(
    'DriverInspectionHistoryScreen ẩn hết 5 ảnh khi lượt kiểm tra bị Yêu cầu chụp lại (rejected) và vẫn hiện khi đã duyệt',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final appState = AppState()
        ..currentUserId = 10
        ..currentUsername = 'taixe_test'
        ..userRoles = ['driver'];

      final records = [
        _sampleInspection(
          id: 202,
          plate: '50H-457.21',
          flagStatus: 'rejected',
          flagReason: 'Ảnh gầm trước bị mờ',
        ),
        _sampleInspection(
          id: 201,
          plate: '50H-457.21',
          flagStatus: 'approved',
        ),
      ];

      await tester.pumpWidget(
        ChangeNotifierProvider<AppState>.value(
          value: appState,
          child: MaterialApp(
            home: DriverInspectionHistoryScreen(
              fetchInspectionsOverride: ({plateNumber, date}) async => records,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Mặc định chọn bản ghi đầu tiên (rejected): ẩn hoàn toàn 5 ảnh đã chụp
      expect(
        find.byKey(const Key('driver_inspection_rejected_photos_hidden')),
        findsOneWidget,
      );
      expect(find.text('5 ảnh chụp chưa đạt yêu cầu'), findsOneWidget);
      expect(find.text('Ghi chú điều hành: Ảnh gầm trước bị mờ'), findsOneWidget);
      expect(find.text('1. Gầm trước'), findsNothing);
      expect(find.text('2. Gầm sau'), findsNothing);
      expect(find.text('3. Hông trái'), findsNothing);
      expect(find.text('4. Hông phải'), findsNothing);
      expect(find.text('5. Táp-lô (ODO)'), findsNothing);

      // Chuyển sang bản ghi đã duyệt: hiển thị đủ 5 ảnh bình thường
      await tester.tap(find.text('Đã Phê Duyệt'));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('driver_inspection_rejected_photos_hidden')),
        findsNothing,
      );
      expect(find.text('1. Gầm trước'), findsOneWidget);
      expect(find.text('2. Gầm sau'), findsOneWidget);
      expect(find.text('3. Hông trái'), findsOneWidget);
      expect(find.text('4. Hông phải'), findsOneWidget);
      expect(find.text('5. Táp-lô (ODO)'), findsOneWidget);
    },
  );

  testWidgets(
    'DriverInspectionHistoryScreen trên màn hình điện thoại (mobile embedded) ẩn 5 ảnh khi bị Yêu cầu chụp lại',
    (tester) async {
      tester.view.physicalSize = const Size(420, 840);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final appState = AppState()
        ..currentUserId = 10
        ..currentUsername = 'taixe_test'
        ..userRoles = ['driver'];

      final records = [
        _sampleInspection(
          id: 301,
          plate: '50H-457.21',
          flagStatus: 'rejected',
          flagReason: 'Chụp lại rõ biển số và bánh xe',
        ),
      ];

      await tester.pumpWidget(
        ChangeNotifierProvider<AppState>.value(
          value: appState,
          child: MaterialApp(
            home: DriverInspectionHistoryScreen(
              fetchInspectionsOverride: ({plateNumber, date}) async => records,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('driver_inspection_rejected_photos_hidden')),
        findsOneWidget,
      );
      expect(find.text('Yêu Cầu Chụp Lại'), findsOneWidget);
      expect(find.text('1. Gầm trước'), findsNothing);
      expect(find.text('5. Táp-lô (ODO)'), findsNothing);
    },
  );

  testWidgets(
    'VehicleInspectionReviewScreen ẩn hết 5 ảnh ngay khi Điều phối bấm Yêu Cầu Chụp Lại và vẫn hiện với lượt đã duyệt',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final records = [
        _sampleInspection(
          id: 501,
          plate: '50H-891.21',
          flagStatus: 'none',
        ),
        _sampleInspection(
          id: 502,
          plate: '50H-449.66',
          flagStatus: 'approved',
        ),
      ];

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: VehicleInspectionReviewScreen(
              fetchInspectionsOverride: ({plateNumber, date}) async {
                if (plateNumber != null && plateNumber.isNotEmpty) {
                  return records
                      .where((r) => r['plate_number'] == plateNumber)
                      .map((r) => Map<String, dynamic>.from(r))
                      .toList();
                }
                return records.map((r) => Map<String, dynamic>.from(r)).toList();
              },
              reviewInspectionOverride: (
                inspectionId, {
                required flagStatus,
                flagReason,
              }) async {
                for (final r in records) {
                  if (r['id'] == inspectionId) {
                    r['flag_status'] = flagStatus;
                    r['flag_reason'] = flagReason ?? '';
                  }
                }
                return {'success': true};
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Lúc đầu ở trạng thái Chờ duyệt -> hiện đủ 5 ảnh
      expect(find.text('1. Gầm trước xe (Cản & Trục lái)'), findsOneWidget);
      expect(find.text('2. Bầu vi sai & Gầm sau xe'), findsOneWidget);
      expect(find.text('3. Hông trái xe (Lốp & Bồn)'), findsOneWidget);
      expect(find.text('4. Hông phải xe (Bình dầu & Lốp)'), findsOneWidget);
      expect(find.text('5. Táp-lô & Đồng hồ ODO'), findsOneWidget);
      expect(
        find.byKey(const Key('vehicle_inspection_rejected_photos_hidden')),
        findsNothing,
      );

      // Nhập ghi chú và bấm "Yêu Cầu Chụp Lại"
      await tester.enterText(
        find.byType(TextField).last,
        'Ảnh mờ không rõ số ODO',
      );
      await tester.tap(find.text('Yêu Cầu Chụp Lại'));
      await tester.pumpAndSettle();

      // Toàn bộ 5 ảnh biến mất, hiện thông báo đã ẩn kèm ghi chú
      expect(
        find.byKey(const Key('vehicle_inspection_rejected_photos_hidden')),
        findsOneWidget,
      );
      expect(find.text('5 ảnh chụp chưa đạt yêu cầu'), findsOneWidget);
      expect(
        find.text('Ghi chú yêu cầu chụp lại: Ảnh mờ không rõ số ODO'),
        findsOneWidget,
      );
      expect(find.text('1. Gầm trước xe (Cản & Trục lái)'), findsNothing);
      expect(find.text('2. Bầu vi sai & Gầm sau xe'), findsNothing);
      expect(find.text('3. Hông trái xe (Lốp & Bồn)'), findsNothing);
      expect(find.text('4. Hông phải xe (Bình dầu & Lốp)'), findsNothing);
      expect(find.text('5. Táp-lô & Đồng hồ ODO'), findsNothing);

      // Chuyển sang xe khác đã duyệt -> lại thấy đủ 5 ảnh bình thường
      await tester.tap(find.text('50H-449.66'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('vehicle_inspection_rejected_photos_hidden')),
        findsNothing,
      );
      expect(find.text('1. Gầm trước xe (Cản & Trục lái)'), findsOneWidget);
      expect(find.text('5. Táp-lô & Đồng hồ ODO'), findsOneWidget);
    },
  );


  testWidgets(
    'VehicleInspectionReviewScreen bấm Duyệt Nhận Chuyến duyệt trực tiếp, không mở dialog gắn đơn hàng',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final records = [
        _sampleInspection(
          id: 601,
          plate: '50H-777.77',
          flagStatus: 'pending',
        ),
      ];
      int reviewCalls = 0;
      String? reviewedStatus;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: VehicleInspectionReviewScreen(
              fetchInspectionsOverride: ({plateNumber, date}) async {
                return records.map((r) => Map<String, dynamic>.from(r)).toList();
              },
              reviewInspectionOverride: (
                inspectionId, {
                required flagStatus,
                flagReason,
              }) async {
                reviewCalls += 1;
                reviewedStatus = flagStatus;
                for (final r in records) {
                  if (r['id'] == inspectionId) {
                    r['flag_status'] = flagStatus;
                    r['flag_reason'] = flagReason ?? '';
                  }
                }
                return {'success': true};
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Bấm nút Duyệt Nhận Chuyến
      await tester.tap(find.text('Duyệt Nhận Chuyến'));
      await tester.pumpAndSettle();

      // Duyệt trực tiếp thành công: đúng 1 lần gọi API với trạng thái approved
      expect(reviewCalls, 1);
      expect(reviewedStatus, 'approved');

      // Không mở dialog gắn đơn hàng (không còn các nút/dialog cũ)
      expect(find.text('Chỉ Duyệt (Chưa gắn đơn)'), findsNothing);
      expect(find.text('Duyệt & Gắn Đơn Hàng'), findsNothing);
      expect(
        find.text('Duyệt Nhận Chuyến & Gắn Đơn Hàng Cho Tài Xế'),
        findsNothing,
      );
      expect(find.text('Chọn đơn hàng vận tải cần gắn cho tài xế:'), findsNothing);

      // SnackBar xác nhận duyệt thành công
      expect(find.text('Đã duyệt nhận chuyến! Xe được phép nhận đơn hàng.'), findsOneWidget);
    },
  );

  testWidgets(
    'VehicleInspectionReviewScreen bấm Bỏ Theo Dõi khi xe đang "Theo dõi": gửi unmonitored, về trạng thái bình thường',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final records = [
        _sampleInspection(
          id: 701,
          plate: '50H-888.88',
          flagStatus: 'monitored',
          flagReason: 'Lệch km hành trình cần theo dõi thêm',
        ),
      ];
      int reviewCalls = 0;
      String? reviewedStatus;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: VehicleInspectionReviewScreen(
              fetchInspectionsOverride: ({plateNumber, date}) async {
                return records.map((r) => Map<String, dynamic>.from(r)).toList();
              },
              reviewInspectionOverride: (
                inspectionId, {
                required flagStatus,
                flagReason,
              }) async {
                reviewCalls += 1;
                reviewedStatus = flagStatus;
                for (final r in records) {
                  if (r['id'] == inspectionId) {
                    r['flag_status'] = flagStatus;
                    r['flag_reason'] = flagReason ?? '';
                  }
                }
                return {'success': true};
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Xe đang "Theo dõi": nút hiển thị "Bỏ Theo Dõi" thay vì "Theo Dõi"
      expect(find.text('Bỏ Theo Dõi'), findsOneWidget);
      expect(find.text('Đang theo dõi'), findsOneWidget);

      // Bấm Bỏ Theo Dõi: đúng 1 lần gọi API với trạng thái unmonitored
      await tester.tap(find.text('Bỏ Theo Dõi'));
      await tester.pumpAndSettle();

      expect(reviewCalls, 1);
      expect(reviewedStatus, 'unmonitored');

      // SnackBar xác nhận bỏ theo dõi thành công
      expect(
        find.text(
          'Đã bỏ theo dõi. Lượt kiểm tra trở về trạng thái bình thường.',
        ),
        findsOneWidget,
      );

      // Sau khi tải lại danh sách, lượt về trạng thái bình thường: nút quay lại "Theo Dõi"
      expect(find.text('Bỏ Theo Dõi'), findsNothing);
      expect(find.text('Theo Dõi'), findsOneWidget);
    },
  );
}
