import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:app_tai_xe/widgets/blinking_fuel_history_button.dart';

void main() {
  group('countPendingFuelRequestsByPlate & normalizeFuelPlateKey', () {
    test('chuẩn hóa biển số và chỉ đếm các đề xuất đổ dầu trạng thái pending', () {
      expect(normalizeFuelPlateKey('50H-449.66'), '50H44966');
      expect(normalizeFuelPlateKey(' 50h 44966 '), '50H44966');

      final counts = countPendingFuelRequestsByPlate([
        {'plate_number': '50H-449.66', 'status': 'pending'},
        {'plate_number': '50H44966', 'status': 'PENDING'},
        {'plate_number': '50H-449.66', 'status': 'approved'},
        {'plate_number': '50E-074.57', 'status': 'completed'},
        {'plate_number': '50E-075.43', 'status': 'rejected'},
        {'plate_number': '50E-147.73', 'status': 'pending'},
        'invalid_entry',
      ]);

      expect(counts['50H44966'], 2);
      expect(counts['50E14773'], 1);
      expect(counts['50E07457'], isNull);
      expect(counts['50E07543'], isNull);
    });
  });

  group('BlinkingFuelHistoryButton', () {
    testWidgets('không nhấp nháy khi không có yêu cầu đổ dầu pending', (
      tester,
    ) async {
      var tapped = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: BlinkingFuelHistoryButton(
                plateNumber: '50E-074.57',
                pendingCount: 0,
                onPressed: () => tapped = true,
              ),
            ),
          ),
        ),
      );

      expect(find.text('Lịch sử dầu'), findsOneWidget);
      expect(find.byIcon(Icons.local_gas_station_outlined), findsOneWidget);
      expect(find.byType(Tooltip), findsNothing);

      await tester.tap(find.text('Lịch sử dầu'));
      expect(tapped, isTrue);
    });

    testWidgets(
      'nhấp nháy đổi màu, hiện badge số lượng khi có yêu cầu pending và dừng khi duyệt xong',
      (tester) async {
        var tapped = false;
        final pendingNotifier = ValueNotifier<int>(2);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Center(
                child: ValueListenableBuilder<int>(
                  valueListenable: pendingNotifier,
                  builder: (_, count, _) => BlinkingFuelHistoryButton(
                    plateNumber: '50H-449.66',
                    pendingCount: count,
                    onPressed: () => tapped = true,
                  ),
                ),
              ),
            ),
          ),
        );

        expect(find.text('Lịch sử dầu'), findsOneWidget);
        expect(find.text('2'), findsOneWidget);
        expect(find.byIcon(Icons.local_gas_station), findsOneWidget);
        expect(find.byType(Tooltip), findsOneWidget);

        Color? readBgColor() {
          final btn = tester.widget<OutlinedButton>(find.byType(OutlinedButton));
          return btn.style?.backgroundColor?.resolve({});
        }

        final colorAtStart = readBgColor();
        await tester.pump(const Duration(milliseconds: 500));
        final colorMidPulse = readBgColor();
        expect(colorAtStart, isNotNull);
        expect(colorMidPulse, isNotNull);
        expect(colorMidPulse, isNot(equals(colorAtStart)));

        await tester.tap(find.text('Lịch sử dầu'));
        expect(tapped, isTrue);

        // Giả lập Admin vừa duyệt xong -> pendingCount về 0 -> tắt blink
        pendingNotifier.value = 0;
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        expect(find.byIcon(Icons.local_gas_station_outlined), findsOneWidget);
        expect(find.text('2'), findsNothing);
        expect(find.byType(Tooltip), findsNothing);

        pendingNotifier.dispose();
      },
    );
  });
}
