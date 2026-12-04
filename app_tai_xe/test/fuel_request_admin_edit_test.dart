import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:app_tai_xe/screens/fuel_request_history_screen.dart';

void main() {
  final sampleRequest = <String, dynamic>{
    'id': 10,
    'plate_number': '50E-477.23',
    'resolved_driver_name': 'Đinh Mậu Quang',
    'gas_station_id': 1,
    'resolved_gas_station_name': 'CH_Xăng Dầu 17',
    'before_odo_km': 123456.0,
    'after_odo_km': 123789.0,
    'liters_filled': 0.0,
    'status': 'completed',
    'approved_by_name': 'admin',
    'ai_ocr_status': 'done',
    'ai_anomaly_flag': true,
    'ai_anomaly_note': 'ODO sau đổ lệch',
    'requested_at': '2026-11-20T07:46:00Z',
  };

  testWidgets('không hiển thị nút Sửa khi người dùng không phải Admin', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: FuelRequestHistoryScreen(
            isAdminOverride: false,
            loadRequestsOverride: () async => [sampleRequest],
            loadGasStationsOverride: () async => const [],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Chi tiết'), findsOneWidget);
    expect(find.text('Sửa'), findsNothing);

    await tester.tap(find.text('Chi tiết'));
    await tester.pumpAndSettle();
    expect(find.text('Sửa thông tin'), findsNothing);
  });

  testWidgets('Admin thấy nút Sửa, validate ODO và lưu thay đổi thành công', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    Map<String, dynamic> currentItem = Map<String, dynamic>.from(sampleRequest);
    int? capturedId;
    Map<String, dynamic>? capturedPayload;
    var mutatedCount = 0;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: FuelRequestHistoryScreen(
            isAdminOverride: true,
            onDataMutated: () => mutatedCount++,
            loadRequestsOverride: () async => [currentItem],
            loadGasStationsOverride: () async => [
              {'id': 1, 'name': 'CH_Xăng Dầu 17'},
              {'id': 2, 'name': 'CH_Xăng Dầu 18'},
            ],
            updateRequestOverride: (id, payload) async {
              capturedId = id;
              capturedPayload = Map<String, dynamic>.from(payload);
              currentItem = {
                ...currentItem,
                ...payload,
                'ai_anomaly_flag': payload['clear_ai_anomaly'] == true
                    ? false
                    : currentItem['ai_anomaly_flag'],
              };
              return {'success': true, 'data': currentItem};
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Sửa'), findsOneWidget);
    await tester.tap(find.text('Sửa'));
    await tester.pumpAndSettle();

    expect(find.text('Chỉnh sửa yêu cầu đổ dầu #10'), findsOneWidget);
    expect(find.text('Chỉ Admin'), findsOneWidget);

    // Thử nhập ODO sau nhỏ hơn ODO trước -> phải báo lỗi và không gọi API
    final afterOdoField = find.widgetWithText(
      TextField,
      'ODO sau khi đổ (km)',
    );
    await tester.enterText(afterOdoField, '120000');
    await tester.tap(find.text('Lưu thay đổi'));
    await tester.pumpAndSettle();
    expect(
      find.text('ODO sau khi đổ không thể nhỏ hơn ODO trước khi đổ.'),
      findsOneWidget,
    );
    expect(capturedId, isNull);

    // Nhập lại đúng ODO sau & Số lít rồi lưu
    await tester.enterText(afterOdoField, '123790');
    final litersField = find.widgetWithText(
      TextField,
      'Số lít dầu thực đổ (lít)',
    );
    await tester.enterText(litersField, '185.5');
    await tester.tap(find.text('Lưu thay đổi'));
    await tester.pumpAndSettle();

    expect(capturedId, 10);
    expect(capturedPayload?['after_odo_km'], 123790.0);
    expect(capturedPayload?['liters_filled'], 185.5);
    expect(capturedPayload?['clear_ai_anomaly'], isTrue);
    expect(mutatedCount, 1);
    expect(find.text('185.5 lít'), findsOneWidget);
    expect(find.text('AI cảnh báo lệch'), findsNothing);
  });
}
