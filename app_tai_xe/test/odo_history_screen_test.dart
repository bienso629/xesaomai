import 'dart:typed_data';

import 'package:app_tai_xe/screens/odo_history_screen.dart';
import 'package:app_tai_xe/services/admin_service.dart';
import 'package:app_tai_xe/services/app_state.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:provider/provider.dart';

Map<String, dynamic> _sampleOdoPayload({bool onlyAnomaly = false}) {
  final allItems = [
    {
      'uid': 'hist:4',
      'id': 4,
      'plate_number': '50H-449.66',
      'vehicle_type': 'Đầu kéo Howo',
      'driver_name': 'Kim Vết',
      'source_type': 'fuel_after',
      'source_label': 'Đổ dầu - Sau khi đổ',
      'order_code': null,
      'odo_km': 11200,
      'km_ocr': 11200,
      'km_diff_ocr': 0,
      'prev_odo_km': 10680,
      'next_odo_km': null,
      'delta_km': 520,
      'liters_filled': 2500,
      'photo_url': '',
      'extra_photo_url': '',
      'recorded_by': 'Kim Vết',
      'recorded_at': '2026-11-25T14:00:00+07:00',
      'note': 'Đổ dầu trạm Thủ Đức',
      'anomaly_flag': false,
      'anomaly_note': null,
    },
    {
      'uid': 'hist:3',
      'id': 3,
      'plate_number': '50H-449.66',
      'vehicle_type': 'Đầu kéo Howo',
      'driver_name': 'Kim Vết',
      'source_type': 'order_pump_slip_before',
      'source_label': 'Giao hàng - B1. Vào nhà máy',
      'order_code': 'SM-2026-088',
      'odo_km': 10680,
      'km_ocr': 10750,
      'km_diff_ocr': -70,
      'prev_odo_km': 10700,
      'next_odo_km': 11200,
      'delta_km': -20,
      'liters_filled': null,
      'photo_url': '',
      'extra_photo_url': '',
      'recorded_by': 'Kim Vết',
      'recorded_at': '2026-11-20T09:00:00+07:00',
      'note': 'B1. Vào nhà máy',
      'anomaly_flag': true,
      'anomaly_note': 'Chỉ số ODO lùi 20 km so với mốc liền trước',
    },
  ];
  final items = onlyAnomaly
      ? allItems.where((e) => e['anomaly_flag'] == true).toList()
      : allItems;

  return {
    'ok': true,
    'data': {
      'items': items,
      'summary': {
        'total_records': items.length,
        'vehicle_count': 1,
        'total_fleet_vehicles': 1,
        'anomaly_count': 1,
        'total_distance_km': 6088,
        'total_liters_filled': 2500,
        'over_fuel_norm_count': 1,
        'overdue_oil_count': 0,
        'overdue_tire_count': 1,
      },
      'vehicle_norms': [
        {
          'plate_number': '50H-449.66',
          'vehicle_type': 'Đầu kéo Howo',
          'driver_name': 'Kim Vết',
          'record_count': 2,
          'total_record_count': 2,
          'anomaly_count': 1,
          'latest_odo_km': 11200,
          'total_distance_km': 6088,
          'total_liters_filled': 2500,
          'fuel_norm_l_per_100km': 32.0,
          'actual_l_per_100km': 41.06,
          'fuel_diff_l_per_100km': 9.06,
          'fuel_status': 'over_norm',
          'oil_change_cycle_km': 10000.0,
          'last_oil_change_km': 2000.0,
          'next_oil_change_km': 12000.0,
          'km_since_oil_change': 9200.0,
          'km_to_next_oil_change': 800.0,
          'oil_progress_pct': 92.0,
          'oil_status': 'due_soon',
          'tire_change_cycle_km': 6000.0,
          'last_tire_change_km': 5112.0,
          'next_tire_change_km': 11112.0,
          'km_since_tire_change': 6088.0,
          'km_to_next_tire_change': -88.0,
          'tire_progress_pct': 101.5,
          'tire_status': 'overdue',
          'norm_note': 'Định mức chuẩn đầu kéo',
        },
      ],
      'plates': ['50H-449.66'],
      'source_types': [
        {'code': 'ALL', 'label': 'Tất cả nghiệp vụ'},
        {'code': 'inspection', 'label': 'Kiểm tra xe tuần (5 ảnh Thứ Bảy)'},
        {'code': 'order_pump_slip_before', 'label': 'Giao hàng - B1. Vào nhà máy'},
        {'code': 'fuel_after', 'label': 'Đổ dầu - Sau khi đổ'},
      ],
    },
  };
}

Widget _wrapWithRole(List<String> roles, Widget child) {
  final state = AppState();
  state.currentUsername = roles.contains('admin') ? 'admin' : 'user_test';
  state.currentFullName = 'Người kiểm thử';
  state.userRoles = roles;
  return ChangeNotifierProvider<AppState>.value(
    value: state,
    child: MaterialApp(home: Scaffold(body: child)),
  );
}

void main() {
  setUpAll(() async {
    await initializeDateFormatting('vi_VN');
  });

  testWidgets('Từ chối vai trò driver truy cập màn hình Lịch sử ODO', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    await tester.pumpWidget(
      _wrapWithRole(
        ['driver'],
        OdoHistoryScreen(
          fetchOdoHistory: ({
            String? plateNumber,
            String? sourceType,
            String? dateFrom,
            String? dateTo,
            String? search,
            bool onlyAnomaly = false,
          }) async => _sampleOdoPayload(onlyAnomaly: onlyAnomaly),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Từ chối quyền truy cập'), findsOneWidget);
  });

  testWidgets(
    'Hiển thị chuỗi lịch sử ODO, lọc bất thường, đối chiếu định mức, chỉnh định mức và xuất Excel',
    (tester) async {
      tester.view.physicalSize = const Size(1800, 960);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      bool lastOnlyAnomaly = false;
      bool exportedCalled = false;
      Map<String, dynamic>? savedNorm;

      await tester.pumpWidget(
        _wrapWithRole(
          ['dispatcher'],
          OdoHistoryScreen(
            fetchOdoHistory: ({
              String? plateNumber,
              String? sourceType,
              String? dateFrom,
              String? dateTo,
              String? search,
              bool onlyAnomaly = false,
            }) async {
              lastOnlyAnomaly = onlyAnomaly;
              return _sampleOdoPayload(onlyAnomaly: onlyAnomaly);
            },
            updateVehicleOdoNorm: ({
              required String plateNumber,
              required double fuelNormLPer100km,
              required double oilChangeCycleKm,
              required double tireChangeCycleKm,
              double? lastOilChangeKm,
              double? lastTireChangeKm,
              String? note,
            }) async {
              savedNorm = {
                'plate': plateNumber,
                'fuel': fuelNormLPer100km,
                'oilCycle': oilChangeCycleKm,
                'tireCycle': tireChangeCycleKm,
                'lastTire': lastTireChangeKm,
              };
              return {'ok': true, 'data': {}};
            },
            exportOdoHistoryExcel: ({
              String? plateNumber,
              String? sourceType,
              String? dateFrom,
              String? dateTo,
              String? search,
              bool onlyAnomaly = false,
            }) async {
              exportedCalled = true;
              return {
                'ok': true,
                'filename': 'Lich_Su_ODO_Dinh_Muc_test.xlsx',
                'bytes': Uint8List.fromList([80, 75, 3, 4]),
              };
            },
            saveExcelFile: (filename, bytes) async => '/tmp/$filename',
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1. Xác nhận hiển thị chuỗi ODO trên Tab 1 (chỉ còn Km (ODO) trước = prev_odo_km và Km (ODO) sau = odo_km)
      expect(find.text('Km AI OCR'), findsNothing);
      expect(find.text('Chỉ số Km (ODO)'), findsNothing);
      expect(find.text('Km (ODO) trước'), findsOneWidget);
      expect(find.text('Km (ODO) sau'), findsOneWidget);
      expect(find.text('10.700 km'), findsOneWidget);
      expect(find.text('11.200 km'), findsOneWidget);
      expect(find.text('10.680 km'), findsNWidgets(2));
      expect(find.text('50H-449.66'), findsWidgets);
      expect(find.text('Đổ dầu - Sau khi đổ'), findsOneWidget);
      expect(find.text('Giao hàng - B1. Vào nhà máy'), findsOneWidget);
      expect(find.textContaining('Đơn: SM-2026-088'), findsOneWidget);

      // 2. Mở dialog xem đối chứng ảnh & thông số OCR
      final photoBtn = find.byKey(const Key('odo_photo_btn_hist:3'));
      await tester.ensureVisible(photoBtn);
      await tester.pumpAndSettle();
      await tester.tap(photoBtn);
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Đối chứng Ảnh gốc Taplo & Chỉ số ODO'),
        findsOneWidget,
      );
      expect(
        find.textContaining('Cảnh báo bất thường ODO: Chỉ số ODO lùi'),
        findsOneWidget,
      );
      await tester.tap(find.text('Đóng'));
      await tester.pumpAndSettle();

      // 3. Bật bộ lọc Chỉ bất thường
      await tester.tap(find.byKey(const Key('odo_anomaly_filter_button')));
      await tester.pumpAndSettle();
      expect(lastOnlyAnomaly, isTrue);
      expect(find.text('Giao hàng - B1. Vào nhà máy'), findsOneWidget);
      expect(find.text('Đổ dầu - Sau khi đổ'), findsNothing);

      // 4. Xuất báo cáo Excel
      await tester.tap(find.byKey(const Key('odo_export_excel_button')));
      await tester.pumpAndSettle();
      expect(exportedCalled, isTrue);
      expect(
        find.textContaining('Đã xuất báo cáo Excel ODO thành công'),
        findsOneWidget,
      );

      // 5. Chuyển sang Tab 2: Đối chiếu định mức
      await tester.tap(find.byKey(const Key('odo_tab_norms')));
      await tester.pumpAndSettle();
      expect(find.text('Vượt định mức'), findsOneWidget);
      expect(find.text('Quá hạn'), findsOneWidget);
      expect(find.text('Sắp đến hạn'), findsOneWidget);

      // 6. Mở Dialog cấu hình định mức và lưu
      final editNormBtn = find.byKey(const Key('odo_norm_edit_50H-449.66'));
      await tester.ensureVisible(editNormBtn);
      await tester.pumpAndSettle();
      await tester.tap(editNormBtn);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('norm_fuel_input')),
        '34.5',
      );
      await tester.tap(find.byKey(const Key('norm_save_button')));
      await tester.pumpAndSettle();
      expect(savedNorm?['plate'], '50H-449.66');
      expect(savedNorm?['fuel'], 34.5);
    },
  );

  test(
    'buildOdoHistoryFallbackData tổng hợp đủ ảnh Taplo từ inspections, fuelRequests và orders (kể cả bản ghi chưa có số Km)',
    () {
      final data = AdminService.buildOdoHistoryFallbackData(
        inspections: [
          {
            'id': 1,
            'plate_number': '50H-449.66',
            'km_confirmed': 12000,
            'km_ocr': 12000,
            'img_dashboard': '/uploads/dash_1.jpg',
            'driver_name': 'Kim Vết',
            'completed_at': '2026-11-25T07:00:00+07:00',
            'check_date': '2026-11-25',
          },
        ],
        fuelRequests: [
          {
            'id': 5,
            'plate_number': '50H-449.66',
            'driver_name': 'Kim Vết',
            'gas_station_name': 'Trạm Thủ Đức',
            'before_odo_km': 12250,
            'before_taplo_photo_url': '/uploads/fuel_b.jpg',
            'requested_at': '2026-11-25T10:00:00+07:00',
            'after_odo_km': 12250,
            'after_taplo_photo_url': '/uploads/fuel_a.jpg',
            'liters_filled': 100,
            'completed_at': '2026-11-25T10:30:00+07:00',
          },
        ],
        orders: [
          {
            'id': 99,
            'order_code': 'SM-099',
            'assigned_vehicle_plate': '50H-449.66',
            'driver_name': 'Kim Vết',
            'pump_slip_before_photo_url': '/uploads/order_b1_only_photo.jpg',
            'pump_slip_before_odo_km': null,
            'pump_slip_before_time': '2026-11-25T13:00:00+07:00',
          },
        ],
        vehicles: [
          {
            'plate_number': '50H-449.66',
            'vehicle_type': 'Đầu kéo Howo',
            'driver_name': 'Kim Vết',
          },
        ],
      );

      expect(data['fallback_mode'], isTrue);
      final items = (data['items'] as List).cast<Map<String, dynamic>>();
      expect(items.length, 4);
      // Bản ghi chỉ có ảnh Taplo (chưa có Km) vẫn xuất hiện đầu tiên vì thời gian mới nhất
      expect(items.first['uid'], 'order_b1:99');
      expect(items.first['photo_url'], '/uploads/order_b1_only_photo.jpg');
      expect(items.first['odo_km'], isNull);

      final norms = (data['vehicle_norms'] as List).cast<Map<String, dynamic>>();
      expect(norms.first['latest_odo_km'], 12250);
      expect(norms.first['total_distance_km'], 250);
      expect(norms.first['total_liters_filled'], 100);
      expect(norms.first['fuel_status'], 'over_norm');
    },
  );

  testWidgets(
    'Cho phép bấm nút AI đọc lại ODO ngay trong dialog ảnh gốc và áp dụng Km xác nhận',
    (tester) async {
      tester.view.physicalSize = const Size(1600, 960);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      double? currentOdo;
      double? currentOcr;
      int fetchCount = 0;
      final reocrCalls = <Map<String, dynamic>>[];

      Map<String, dynamic> buildPayload() => {
        'ok': true,
        'data': {
          'items': [
            {
              'uid': 'order_b3:546',
              'id': null,
              'plate_number': '50H-449.66',
              'vehicle_type': 'Đầu kéo Howo',
              'driver_name': 'Huỳnh Hoài Hận',
              'source_type': 'order_arrival_photo',
              'source_label': 'Giao hàng - B3. Đến công trình',
              'source_id': 546,
              'order_code': '281199-26',
              'odo_km': currentOdo,
              'km_ocr': currentOcr,
              'km_diff_ocr': null,
              'prev_odo_km': 282419,
              'delta_km': currentOdo != null ? currentOdo! - 282419 : null,
              'liters_filled': null,
              'photo_url': '/uploads/orders/order_546_arrival.jpg',
              'extra_photo_url': '',
              'recorded_by': 'Huỳnh Hoài Hận',
              'recorded_at': '2026-11-28T02:26:55+07:00',
              'note': 'B3. Đến công trình',
              'anomaly_flag': false,
              'anomaly_note': null,
            },
          ],
          'summary': {
            'total_records': 1,
            'vehicle_count': 1,
            'total_fleet_vehicles': 1,
            'anomaly_count': 0,
            'total_distance_km': currentOdo != null ? 92 : 0,
            'total_liters_filled': 0,
            'over_fuel_norm_count': 0,
            'overdue_oil_count': 0,
            'overdue_tire_count': 0,
          },
          'vehicle_norms': [],
          'plates': ['50H-449.66'],
          'source_types': [
            {'code': 'ALL', 'label': 'Tất cả nghiệp vụ'},
            {
              'code': 'order_arrival_photo',
              'label': 'Giao hàng - B3. Đến công trình',
            },
          ],
        },
      };

      await tester.pumpWidget(
        _wrapWithRole(
          ['dispatcher'],
          OdoHistoryScreen(
            fetchOdoHistory: ({
              String? plateNumber,
              String? sourceType,
              String? dateFrom,
              String? dateTo,
              String? search,
              bool onlyAnomaly = false,
            }) async {
              fetchCount++;
              return buildPayload();
            },
            reocrOdoRecord: ({
              int? historyId,
              required String sourceType,
              int? sourceId,
              required String plateNumber,
              String? photoUrl,
              String? orderCode,
              String? recordedAt,
              String? recordedBy,
              String? note,
              String? extraPhotoUrl,
              double? litersFilled,
              bool overwriteConfirmed = false,
              double? applyOdoKm,
            }) async {
              reocrCalls.add({
                'sourceType': sourceType,
                'sourceId': sourceId,
                'plateNumber': plateNumber,
                'photoUrl': photoUrl,
                'overwriteConfirmed': overwriteConfirmed,
                'applyOdoKm': applyOdoKm,
              });
              currentOdo = 282511;
              currentOcr = 282511;
              return {
                'ok': true,
                'readable': true,
                'updated': true,
                'updated_confirmed': true,
                'history_id': 99,
                'ai_odo_km': 282511.0,
                'odo_km': 282511.0,
                'km_ocr': 282511.0,
                'raw_text': '282511',
                'confidence': 0.98,
                'summary': 'Đọc rõ đồng hồ ODO 282511 km.',
                'anomaly': false,
                'anomaly_note': '',
                'message':
                    'AI đã đọc ODO 282511 km và tự động cập nhật Km xác nhận + Km AI OCR.',
              };
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('odo_row_ai_reocr_btn_order_b3:546')),
        findsOneWidget,
      );

      // Mở dialog xem ảnh đối chứng
      await tester.tap(find.byKey(const Key('odo_photo_btn_order_b3:546')));
      await tester.pumpAndSettle();

      final aiBtn = find.byKey(const Key('odo_dialog_ai_reocr_button'));
      expect(aiBtn, findsOneWidget);
      expect(find.text('AI đọc lại ODO'), findsOneWidget);

      // Bấm AI đọc lại ODO
      await tester.tap(aiBtn);
      await tester.pumpAndSettle();

      expect(reocrCalls.length, 1);
      expect(reocrCalls.first['sourceType'], 'order_arrival_photo');
      expect(reocrCalls.first['sourceId'], 546);
      expect(reocrCalls.first['plateNumber'], '50H-449.66');
      expect(fetchCount, greaterThanOrEqualTo(2));
      expect(find.textContaining('282.511 km'), findsWidgets);
      expect(find.textContaining('AI đã đọc ODO 282511 km'), findsOneWidget);
    },
  );
}
