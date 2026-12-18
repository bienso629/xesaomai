import 'package:flutter/material.dart';
import '../models/inspection_model.dart';

class CameraOverlayPainter extends CustomPainter {
  final InspectionStep step;
  final VehicleType vehicleType;

  CameraOverlayPainter({required this.step, required this.vehicleType});

  @override
  void paint(Canvas canvas, Size size) {
    final backgroundPaint = Paint()
      ..color = Colors.black.withValues(alpha: 0.55)
      ..style = PaintingStyle.fill;

    final borderPaint = Paint()
      ..color = Colors.amberAccent
      ..strokeWidth = 2.5
      ..style = PaintingStyle.stroke;

    // Vùng chụp trung tâm (Target box)
    final targetRect = Rect.fromCenter(
      center: Offset(size.width / 2, size.height / 2),
      width: size.width * 0.88,
      height: size.height * 0.55,
    );

    // Vẽ nền mờ xung quanh ngoài targetRect
    final path = Path()
      ..addRect(Rect.fromLTWH(0, 0, size.width, size.height))
      ..addRRect(RRect.fromRectAndRadius(targetRect, const Radius.circular(16)))
      ..fillType = PathFillType.evenOdd;
    canvas.drawPath(path, backgroundPaint);

    // Vẽ viền targetRect
    canvas.drawRRect(
      RRect.fromRectAndRadius(targetRect, const Radius.circular(16)),
      borderPaint,
    );

    // Vẽ khung mẫu mô phỏng xe theo từng bước & chủng loại xe
    switch (step) {
      case InspectionStep.front:
        _drawFrontGuide(canvas, targetRect);
        break;
      case InspectionStep.frontTiresRight:
        _drawTiresGuide(canvas, targetRect);
        break;
      case InspectionStep.fuelTankRight:
        _drawFuelTankGuide(canvas, targetRect);
        break;
      case InspectionStep.trailerRightFlank:
        _drawFlankGuideline(canvas, targetRect);
        break;
      case InspectionStep.trailerRear:
        _drawRearGuide(canvas, targetRect);
        break;
      case InspectionStep.trailerLeftFlank:
        _drawFlankGuideline(canvas, targetRect);
        break;
      case InspectionStep.fifthWheelLanding:
        _drawFifthWheelGuide(canvas, targetRect);
        break;
      case InspectionStep.dashboard:
        _drawDashboardGuideline(canvas, targetRect);
        break;
    }
  }

  void _drawFrontGuide(Canvas canvas, Rect rect) {
    final paint = Paint()
      ..color = Colors.yellowAccent.withValues(alpha: 0.8)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.0;

    final axleY = rect.bottom - rect.height * 0.35;
    canvas.drawLine(
      Offset(rect.left + 30, axleY),
      Offset(rect.right - 30, axleY),
      paint,
    );

    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(rect.left + 20, axleY - 40, 50, 90),
        const Radius.circular(8),
      ),
      paint,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(rect.right - 70, axleY - 40, 50, 90),
        const Radius.circular(8),
      ),
      paint,
    );
  }

  void _drawTiresGuide(Canvas canvas, Rect rect) {
    final paint = Paint()
      ..color = Colors.lightBlueAccent.withValues(alpha: 0.8)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.0;

    canvas.drawCircle(Offset(rect.left + 90, rect.bottom - 50), 40, paint);
    canvas.drawCircle(Offset(rect.right - 90, rect.bottom - 50), 40, paint);
  }

  void _drawFuelTankGuide(Canvas canvas, Rect rect) {
    final paint = Paint()
      ..color = Colors.orangeAccent.withValues(alpha: 0.8)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.0;

    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(center: rect.center, width: rect.width * 0.6, height: rect.height * 0.4),
        const Radius.circular(12),
      ),
      paint,
    );
  }

  void _drawRearGuide(Canvas canvas, Rect rect) {
    final paint = Paint()
      ..color = Colors.redAccent.withValues(alpha: 0.8)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.0;

    final centerAxle = rect.center;
    canvas.drawCircle(centerAxle, 30, paint);
    canvas.drawLine(
      Offset(rect.left + 20, centerAxle.dy),
      Offset(rect.right - 20, centerAxle.dy),
      paint,
    );
  }

  void _drawFifthWheelGuide(Canvas canvas, Rect rect) {
    final paint = Paint()
      ..color = Colors.cyanAccent.withValues(alpha: 0.8)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.0;

    canvas.drawCircle(rect.center, 45, paint);
  }

  void _drawFlankGuideline(Canvas canvas, Rect rect) {
    final paint = Paint()
      ..color = Colors.greenAccent.withValues(alpha: 0.8)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.0;

    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(rect.left + 30, rect.top + 20, rect.width - 60, rect.height * 0.5),
        const Radius.circular(20),
      ),
      paint,
    );

    canvas.drawCircle(Offset(rect.left + 80, rect.bottom - 45), 35, paint);
    canvas.drawCircle(Offset(rect.right - 80, rect.bottom - 45), 35, paint);
  }

  void _drawDashboardGuideline(Canvas canvas, Rect rect) {
    final paint = Paint()
      ..color = Colors.orangeAccent.withValues(alpha: 0.8)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.0;

    final odoRect = Rect.fromCenter(
      center: rect.center,
      width: rect.width * 0.65,
      height: rect.height * 0.35,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(odoRect, const Radius.circular(10)),
      paint,
    );
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => true;
}
