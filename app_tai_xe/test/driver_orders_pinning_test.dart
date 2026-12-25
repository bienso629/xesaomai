import 'package:flutter_test/flutter_test.dart';
import 'package:app_tai_xe/screens/driver_orders_screen.dart';

void main() {
  test('Đơn đang chạy luôn được ghim lên đầu, phía trên đơn chờ và đơn cũ', () {
    final orders = <Map<String, dynamic>>[
      {'id': 500, 'order_code': 'DONE-NEW', 'status': 'completed'},
      {'id': 499, 'order_code': 'CANCEL-NEW', 'status': 'cancelled'},
      {'id': 498, 'order_code': 'WAIT-NEW', 'status': 'waiting'},
      {'id': 497, 'order_code': 'ASSIGN-OLD', 'status': 'assigned'},
      {'id': 496, 'order_code': 'RUN-OLD', 'status': 'in_transit'},
      {'id': 495, 'order_code': 'WAIT-OLD', 'status': 'waiting'},
      {'id': 510, 'order_code': 'ASSIGN-NEW', 'status': 'assigned'},
      {'id': 490, 'order_code': 'RUN-ARRIVED', 'status': 'arrived'},
      {'id': 520, 'order_code': 'RUN-NEW', 'status': 'in_progress'},
    ];

    DriverOrdersScreen.sortOrdersForDriver(orders);

    expect(
      orders.map((o) => o['order_code']).toList(),
      equals([
        'RUN-NEW',
        'RUN-OLD',
        'RUN-ARRIVED',
        'ASSIGN-NEW',
        'ASSIGN-OLD',
        'WAIT-NEW',
        'WAIT-OLD',
        'DONE-NEW',
        'CANCEL-NEW',
      ]),
    );
  });

  test('isRunningOrderStatus nhận diện đúng các trạng thái đang chạy', () {
    for (final st in [
      'in_progress',
      'in_transit',
      'arrived',
      'pumping',
      'pumped',
      ' IN_TRANSIT ',
    ]) {
      expect(DriverOrdersScreen.isRunningOrderStatus(st), isTrue);
    }
    for (final st in ['assigned', 'waiting', 'pending', 'completed', 'cancelled']) {
      expect(DriverOrdersScreen.isRunningOrderStatus(st), isFalse);
    }
  });
}
