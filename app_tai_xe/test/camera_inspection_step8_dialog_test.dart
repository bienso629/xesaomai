import 'dart:async';

import 'package:app_tai_xe/screens/camera_inspection_screen.dart';
import 'package:app_tai_xe/widgets/center_loading_overlay.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'Bước 8 Taplo: nhập tay ODO khi AI đang đọc rồi bấm Hoàn tất kiểm tra không văng lỗi dispose/_dependents',
    (tester) async {
      final ocrCompleter = Completer<Map<String, dynamic>>();
      TaploOcrConfirmResult? dialogResult;
      bool loadingOpen = false;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) {
                return Center(
                  child: ElevatedButton(
                    onPressed: () async {
                      final res = await showDialog<TaploOcrConfirmResult>(
                        context: context,
                        barrierDismissible: false,
                        builder: (_) => TaploOcrConfirmDialog(
                          plateNumber: '50F-220.83',
                          taploPath: '/tmp/non_existent_taplo_test.jpg',
                          uploadImage: (_) async => {
                            'success': true,
                            'url':
                                'https://saomai-api.type.vn/uploads/taplo_step8.jpg',
                          },
                          ocrTaploPhoto: ({
                            required String plateNumber,
                            required String photoUrl,
                            required String filename,
                            String? contextLabel,
                          }) =>
                              ocrCompleter.future,
                        ),
                      );
                      dialogResult = res;
                      if (res != null && !res.isRetake && context.mounted) {
                        loadingOpen = true;
                        showDialog<void>(
                          context: context,
                          barrierDismissible: false,
                          builder: (_) => const PopScope(
                            canPop: false,
                            child: Material(
                              type: MaterialType.transparency,
                              child: CenterLoadingBox(
                                message: 'Đang tải 8 ảnh lên máy chủ...',
                              ),
                            ),
                          ),
                        );
                      }
                    },
                    child: const Text('Mở Bước 8'),
                  ),
                );
              },
            ),
          ),
        ),
      );

      // Mở hộp thoại xác nhận bước 8
      await tester.tap(find.text('Mở Bước 8'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.text('Xác nhận đồng hồ Táp-lô (Bước 8/8)'), findsOneWidget);
      expect(
        find.textContaining('Đang tự động đọc số km từ ảnh'),
        findsOneWidget,
      );

      // Focus vào ô nhập tay và gõ 123456 đúng như video thực tế
      final inputFinder = find.byKey(const ValueKey('taplo_odo_manual_input'));
      await tester.tap(inputFinder);
      await tester.pump();
      await tester.enterText(inputFinder, '123456');
      await tester.pump();

      // Bấm Hoàn tất kiểm tra khi AI OCR vẫn chưa trả về và TextField đang focus
      await tester.tap(find.text('Hoàn tất'));

      // Chạy từng frame xuyên suốt thời gian exit transition của AlertDialog
      // để chắc chắn không có lỗi TextEditingController disposed hay _dependents.isEmpty
      for (int i = 0; i < 12; i++) {
        await tester.pump(const Duration(milliseconds: 30));
        expect(tester.takeException(), isNull);
      }

      expect(dialogResult, isNotNull);
      expect(dialogResult!.isRetake, isFalse);
      expect(dialogResult!.finalKm, 123456);
      expect(dialogResult!.ocrKm, 123456);
      expect(
        dialogResult!.uploadedTaploUrl,
        'https://saomai-api.type.vn/uploads/taplo_step8.jpg',
      );
      expect(loadingOpen, isTrue);
      expect(find.text('Đang tải 8 ảnh lên máy chủ...'), findsOneWidget);

      // Giả lập API AI OCR trả kết quả trễ SAU KHI hộp thoại đã đóng hoàn toàn
      ocrCompleter.complete({
        'success': true,
        'readable': true,
        'odo_km': 123456,
        'previous_km': 123000,
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Bước 8 Taplo: bấm Chụp lại khi đang nhập tay không gây lỗi dispose controller',
    (tester) async {
      TaploOcrConfirmResult? dialogResult;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () async {
                  dialogResult = await showDialog<TaploOcrConfirmResult>(
                    context: context,
                    barrierDismissible: false,
                    builder: (_) => TaploOcrConfirmDialog(
                      plateNumber: '50F-220.83',
                      taploPath: '',
                    ),
                  );
                },
                child: const Text('Mở lại'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Mở lại'));
      await tester.pumpAndSettle();

      final inputFinder = find.byKey(const ValueKey('taplo_odo_manual_input'));
      await tester.tap(inputFinder);
      await tester.enterText(inputFinder, '99999');
      await tester.pump();

      await tester.tap(find.text('Chụp lại'));
      for (int i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 30));
        expect(tester.takeException(), isNull);
      }

      expect(dialogResult, isNotNull);
      expect(dialogResult!.isRetake, isTrue);
    },
  );

  testWidgets(
    'Bước 8 Taplo: AI đọc được số km tự điền vào ô nhập và cho phép hoàn tất',
    (tester) async {
      TaploOcrConfirmResult? dialogResult;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () async {
                  dialogResult = await showDialog<TaploOcrConfirmResult>(
                    context: context,
                    barrierDismissible: false,
                    builder: (_) => TaploOcrConfirmDialog(
                      plateNumber: '50F-220.83',
                      taploPath: '/tmp/non_existent_taplo_ai.jpg',
                      uploadImage: (_) async => {
                        'success': true,
                        'url': 'https://saomai-api.type.vn/uploads/taplo_ai.jpg',
                      },
                      ocrTaploPhoto: ({
                        required String plateNumber,
                        required String photoUrl,
                        required String filename,
                        String? contextLabel,
                      }) async => {
                        'success': true,
                        'readable': true,
                        'odo_km': 125800,
                        'previous_km': 125000,
                        'anomaly': false,
                      },
                    ),
                  );
                },
                child: const Text('Mở AI'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Mở AI'));
      await tester.pumpAndSettle();

      expect(find.text('125800'), findsOneWidget);
      expect(find.textContaining('125.000 km'), findsOneWidget);

      await tester.tap(find.text('Hoàn tất'));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(dialogResult, isNotNull);
      expect(dialogResult!.isRetake, isFalse);
      expect(dialogResult!.finalKm, 125800);
      expect(dialogResult!.ocrKm, 125800);
      expect(dialogResult!.kmFlagged, isFalse);
    },
  );
}
