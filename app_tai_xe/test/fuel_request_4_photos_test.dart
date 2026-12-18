import 'package:app_tai_xe/screens/driver_schedule_screen.dart';
import 'package:app_tai_xe/screens/fuel_request_history_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'Bước 2 Đổ dầu: bắt buộc chụp đủ 3 ảnh (Taplo sau, Miệng bình dầu đầy, Phiếu dầu) mới mở nút Hoàn tất',
    (tester) async {
      final captureQueue = <String>[
        '/uploads/after_taplo.jpg',
        '/uploads/receipt.jpg',
        '/uploads/tank_full.jpg',
      ];
      int captureIndex = 0;
      Map<String, dynamic>? submittedPayload;
      bool? dialogOutcome;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => Center(
                child: ElevatedButton(
                  onPressed: () async {
                    dialogOutcome = await showDialog<bool>(
                      context: context,
                      barrierDismissible: false,
                      builder: (_) => CompleteFuelRequestDialog(
                        requestId: 77,
                        plate: '50F-220.83',
                        resolveImageUrl: (_) => '',
                        capturePhoto: () async {
                          if (captureIndex < captureQueue.length) {
                            return captureQueue[captureIndex++];
                          }
                          return null;
                        },
                        ocrTaploPhoto: ({
                          required String plateNumber,
                          required String photoUrl,
                          required String contextLabel,
                        }) async => {
                          'success': true,
                          'readable': true,
                          'odo_km': 124500.0,
                        },
                        submitComplete: ({
                          required int requestId,
                          required String afterTaploPhotoUrl,
                          required String fuelTankPhotoUrl,
                          required String fuelReceiptPhotoUrl,
                          required double afterOdoKm,
                          double? litersFilled,
                          String? note,
                          double? gpsLat,
                          double? gpsLng,
                        }) async {
                          submittedPayload = {
                            'request_id': requestId,
                            'after_taplo_photo_url': afterTaploPhotoUrl,
                            'fuel_tank_photo_url': fuelTankPhotoUrl,
                            'fuel_receipt_photo_url': fuelReceiptPhotoUrl,
                            'after_odo_km': afterOdoKm,
                            'liters_filled': litersFilled,
                            'note': note,
                          };
                          return {'success': true};
                        },
                      ),
                    );
                  },
                  child: const Text('Mở Nghiệm Thu'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Mở Nghiệm Thu'));
      await tester.pumpAndSettle();

      expect(
        find.text('Bước 2: Nghiệm thu sau đổ dầu - Xe 50F-220.83'),
        findsOneWidget,
      );
      expect(
        find.text('1. Ảnh Đồng hồ Taplo sau khi đổ (* Bắt buộc)'),
        findsOneWidget,
      );
      expect(
        find.text('2. Ảnh Miệng bình dầu đầy (* Bắt buộc)'),
        findsOneWidget,
      );
      expect(
        find.text('3. Ảnh Phiếu dầu / Phiếu nhận dầu (* Bắt buộc)'),
        findsOneWidget,
      );

      ElevatedButton submitButton() => tester.widget<ElevatedButton>(
            find.byKey(const ValueKey('fuel_complete_submit_btn')),
          );

      // Ban đầu nút Hoàn tất phải bị khóa
      expect(submitButton().onPressed, isNull);

      // 1. Chụp Taplo sau -> AI điền 124500, vẫn thiếu 2 ảnh -> vẫn khóa
      await tester.tap(find.byKey(const ValueKey('fuel_capture_after_taplo_btn')));
      await tester.pumpAndSettle();
      expect(find.text('124500'), findsOneWidget);
      expect(submitButton().onPressed, isNull);

      // 2. Chụp Phiếu dầu trước (chưa chụp Miệng bình dầu đầy) -> vẫn khóa
      final receiptBtn = find.byKey(const ValueKey('fuel_capture_receipt_btn'));
      await tester.ensureVisible(receiptBtn);
      await tester.tap(receiptBtn);
      await tester.pumpAndSettle();
      expect(submitButton().onPressed, isNull);

      // 3. Chụp Miệng bình dầu đầy -> đủ cả 3 ảnh sau đổ (tổng 4 hình) -> mở nút
      final tankBtn = find.byKey(const ValueKey('fuel_capture_tank_full_btn'));
      await tester.ensureVisible(tankBtn);
      await tester.tap(tankBtn);
      await tester.pumpAndSettle();
      expect(find.text('2. Đã chụp Ảnh Miệng bình dầu đầy'), findsOneWidget);
      expect(submitButton().onPressed, isNotNull);

      // Nhập thêm số lít và ghi chú rồi bấm Hoàn tất
      await tester.enterText(
        find.byKey(const ValueKey('fuel_liters_input')),
        '185.5',
      );
      await tester.enterText(
        find.byKey(const ValueKey('fuel_completion_note_input')),
        'Đổ đầy bình',
      );
      await tester.pump();

      final submitBtnFinder = find.byKey(
        const ValueKey('fuel_complete_submit_btn'),
      );
      await tester.ensureVisible(submitBtnFinder);
      await tester.tap(submitBtnFinder);

      for (int i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 30));
        expect(tester.takeException(), isNull);
      }

      expect(dialogOutcome, isTrue);
      expect(submittedPayload, isNotNull);
      expect(submittedPayload!['request_id'], 77);
      expect(submittedPayload!['after_taplo_photo_url'], '/uploads/after_taplo.jpg');
      expect(submittedPayload!['fuel_tank_photo_url'], '/uploads/tank_full.jpg');
      expect(submittedPayload!['fuel_receipt_photo_url'], '/uploads/receipt.jpg');
      expect(submittedPayload!['after_odo_km'], 124500.0);
      expect(submittedPayload!['liters_filled'], 185.5);
      expect(submittedPayload!['note'], 'Đổ đầy bình');
    },
  );

  testWidgets(
    'Màn Lịch sử Đổ dầu hiển thị đủ 4/4 ảnh gồm Ảnh Miệng bình dầu đầy',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final req = <String, dynamic>{
        'id': 88,
        'plate_number': '50F-220.83',
        'resolved_driver_name': 'Nguyễn Văn Cu',
        'gas_station_id': 1,
        'resolved_gas_station_name': 'CH Xăng Dầu 17',
        'before_odo_km': 124000.0,
        'after_odo_km': 124500.0,
        'liters_filled': 185.5,
        'before_taplo_photo_url': '/uploads/before.jpg',
        'after_taplo_photo_url': '/uploads/after.jpg',
        'fuel_tank_photo_url': '/uploads/tank.jpg',
        'fuel_receipt_photo_url': '/uploads/receipt.jpg',
        'status': 'completed',
        'approved_by_name': 'admin',
        'requested_at': '2026-12-18T08:00:00Z',
      };

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: FuelRequestHistoryScreen(
              isAdminOverride: false,
              loadRequestsOverride: () async => [req],
              loadGasStationsOverride: () async => const [],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('4/4 ảnh'), findsOneWidget);

      await tester.tap(find.text('Chi tiết'));
      await tester.pumpAndSettle();

      expect(find.text('1. Taplo trước đổ'), findsOneWidget);
      expect(find.text('2. Taplo sau đổ'), findsOneWidget);
      expect(find.text('3. Miệng bình dầu đầy'), findsOneWidget);
      expect(find.text('4. Phiếu dầu'), findsOneWidget);
    },
  );
}
