import 'dart:io';
import 'dart:math';
import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import '../widgets/center_loading_overlay.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:provider/provider.dart';
import '../models/inspection_model.dart';
import '../services/app_state.dart';
import '../services/admin_service.dart';
import '../services/gps_service.dart';
import 'breakdown_dialog.dart';

class CameraInspectionScreen extends StatefulWidget {
  const CameraInspectionScreen({super.key});

  @override
  State<CameraInspectionScreen> createState() => _CameraInspectionScreenState();
}

class _CameraInspectionScreenState extends State<CameraInspectionScreen> with WidgetsBindingObserver {
  CameraController? _cameraController;
  bool _isCameraReady = false;
  bool _isCapturing = false;
  // 'checking' | 'granted' | 'denied' | 'permanentlyDenied' | 'noCamera' | 'error'
  String _permissionState = 'checking';
  int _currentStepIndex = 0;
  bool _flashOn = true; // Mặc định bật cho 2 bước đầu (gầm trước, gầm sau)
  // Cờ ghi nhớ người dùng đã tự bật/tắt flash: khi đã tự chọn thì giữ nguyên
  // lựa chọn ở các bước tiếp theo, không áp lại mặc định của từng bước nữa.
  bool _userFlashOverride = false;
  final List<PhotoMetadata> _capturedPhotos = [];

  // GPS thật của thiết bị: mỗi ảnh lấy tọa độ ngay lúc bấm chụp, không có thì không cho chụp tiếp
  GpsFix? _lastGpsFix;
  bool _isLocating = false;
  String? _gpsErrorMessage;

  final List<Map<String, dynamic>> _stepsConfig = [
    {
      'step': InspectionStep.frontUndercarriage,
      'title': "1. Gầm trước",
      'guide': "Chụp rõ cản trước, trục lái và 2 bánh xe trước.",
      'flashDefault': true,
    },
    {
      'step': InspectionStep.rearUndercarriage,
      'title': "2. Gầm sau",
      'guide': "Chụp rõ bầu vi sai và cụm nhíp cầu sau.",
      'flashDefault': true,
    },
    {
      'step': InspectionStep.leftFlank,
      'title': "3. Hông trái",
      'guide': "Chụp dọc toàn bộ sườn bên trái xe bao gồm dàn lốp và thân bồn.",
      'flashDefault': false,
    },
    {
      'step': InspectionStep.rightFlank,
      'title': "4. Hông phải",
      'guide': "Chụp dọc toàn bộ sườn bên phải xe bao gồm dàn lốp và bình nhiên liệu.",
      'flashDefault': false,
    },
    {
      'step': InspectionStep.dashboard,
      'title': "5. Táp lô (Đồng hồ ODO)",
      'guide': "Chụp rõ dãy số hiển thị km hành trình trên đồng hồ.",
      'flashDefault': false,
    },
  ];

  /// Lấy GPS lúc mở màn để tài xế thấy ngay tình trạng định vị (và xin quyền sớm).
  Future<void> _initGpsLocation() async {
    await _fetchGps();
  }

  Future<GpsFix?> _fetchGps() async {
    if (mounted) {
      setState(() {
        _isLocating = true;
        _gpsErrorMessage = null;
      });
    }
    try {
      final fix = await GpsService.getCurrentFix();
      if (mounted) setState(() => _lastGpsFix = fix);
      return fix;
    } on GpsException catch (e) {
      if (mounted) setState(() => _gpsErrorMessage = e.message);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            backgroundColor: Colors.red.shade700,
            content: Text(e.message),
            action: (e.needsAppSettings || e.needsLocationSettings)
                ? SnackBarAction(
                    label: "Mở Cài đặt",
                    textColor: Colors.white,
                    onPressed: () => GpsService.openSettingsFor(e),
                  )
                : null,
          ),
        );
      }
      return null;
    } finally {
      if (mounted) setState(() => _isLocating = false);
    }
  }

  @override
  void initState() {
    super.initState();
    _initGpsLocation();
    _flashOn = _stepsConfig[_currentStepIndex]['flashDefault'];
    WidgetsBinding.instance.addObserver(this);
    _requestPermissionAndInitCamera();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _cameraController?.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState lifecycle) {
    // Giải phóng camera khi app vào nền, mở lại khi quay về (kể cả sau khi cấp quyền trong Cài đặt)
    if (lifecycle == AppLifecycleState.inactive || lifecycle == AppLifecycleState.paused) {
      final c = _cameraController;
      _cameraController = null;
      if (mounted) setState(() => _isCameraReady = false);
      c?.dispose();
    } else if (lifecycle == AppLifecycleState.resumed && _cameraController == null) {
      _requestPermissionAndInitCamera();
    }
  }

  Future<void> _requestPermissionAndInitCamera() async {
    if (mounted) setState(() => _permissionState = 'checking');
    final status = await Permission.camera.request();
    if (!mounted) return;
    if (status.isPermanentlyDenied || status.isRestricted) {
      setState(() => _permissionState = 'permanentlyDenied');
      return;
    }
    if (!status.isGranted && !status.isLimited) {
      setState(() => _permissionState = 'denied');
      return;
    }
    try {
      final cameras = await availableCameras();
      if (cameras.isEmpty) {
        if (mounted) setState(() => _permissionState = 'noCamera');
        return;
      }
      final back = cameras.firstWhere(
        (c) => c.lensDirection == CameraLensDirection.back,
        orElse: () => cameras.first,
      );
      final controller = CameraController(back, ResolutionPreset.high, enableAudio: false);
      await controller.initialize();
      await _applyFlash(controller);
      if (!mounted) {
        controller.dispose();
        return;
      }
      setState(() {
        _cameraController = controller;
        _isCameraReady = true;
        _permissionState = 'granted';
      });
    } on CameraException catch (e) {
      if (!mounted) return;
      setState(() => _permissionState = e.code == 'CameraAccessDenied' ? 'denied' : 'error');
    }
  }

  Future<void> _openBreakdownDialog() async {
    // Giải phóng camera đang giữ bởi màn hình kiểm tra để hộp thoại Báo hỏng
    // mở camera chụp ảnh hiện trường không bị xung đột phần cứng trên Android.
    final c = _cameraController;
    _cameraController = null;
    if (mounted) setState(() => _isCameraReady = false);
    await c?.dispose();
    if (!mounted) return;
    await showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => const BreakdownDialog(),
    );
    if (mounted && _cameraController == null) {
      await _requestPermissionAndInitCamera();
    }
  }

  Future<void> _applyFlash([CameraController? c]) async {
    final controller = c ?? _cameraController;
    if (controller == null || !controller.value.isInitialized) return;
    try {
      await controller.setFlashMode(_flashOn ? FlashMode.always : FlashMode.off);
    } catch (_) {}
  }

  Future<void> _takePicture() async {
    final controller = _cameraController;
    if (controller == null || !controller.value.isInitialized || _isCapturing) return;
    setState(() => _isCapturing = true);
    try {
      // Ép áp dụng lại chế độ đèn flash NGAY TRƯỚC khi bấm máy. Một số thiết bị
      // Android (Vivo, Oppo, Xiaomi...) tự đặt lại flash mode sau mỗi lần chụp
      // khiến lệnh tắt flash bị bỏ qua, nên phải gọi lại trước mỗi lần chụp.
      await _applyFlash(controller);
      final gpsFuture = _fetchGps();
      final file = await controller.takePicture();
      // Áp dụng lại sau khi chụp để đèn preview khớp với chế độ đã chọn.
      await _applyFlash(controller);
      final gps = await gpsFuture;
      if (gps == null) {
        // Ảnh không có GPS thì không được tính, tài xế phải chụp lại bước này.
        return;
      }
      _onStepCaptured(file.path, gps);
    } on CameraException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(backgroundColor: Colors.red.shade700, content: Text("Chụp ảnh thất bại: ${e.description ?? e.code}")),
        );
      }
    } finally {
      if (mounted) setState(() => _isCapturing = false);
    }
  }

  void _onStepCaptured(String capturedPath, GpsFix gps) {
    final state = context.read<AppState>();
    final currentConfig = _stepsConfig[_currentStepIndex];

    // Giả lập kiểm tra chất lượng ảnh (độ sáng, độ nét, bánh xe)
    final randomQualityCheck = Random().nextDouble();
    if (randomQualityCheck < 0.05) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          backgroundColor: Colors.redAccent,
          content: Text("Ảnh quá tối hoặc không thấy bánh xe trong khung! Vui lòng chụp lại."),
        ),
      );
      return;
    }

    // Tạo metadata cho ảnh
    bool hasAnomaly = false;
    String? reason;
    if (_currentStepIndex == 0) {
      hasAnomaly = true;
      reason = "Phát hiện vệt ướt nghi rò rỉ dầu dưới gầm trước (so với hôm qua)";
    }

    final metadata = PhotoMetadata(
      stepName: currentConfig['title'],
      imagePath: capturedPath,
      timestamp: gps.capturedAt,
      latitude: gps.lat,
      longitude: gps.lng,
      accuracy: gps.accuracy,
      vehiclePlate: state.selectedPlate,
      driverId: state.currentDriverId,
      deviceId: "DEV-VIVO-Y21-9982",
      hasFlash: _flashOn,
      flagAnomaly: hasAnomaly,
      anomalyReason: reason,
    );

    _capturedPhotos.add(metadata);

    if (_currentStepIndex < 4) {
      setState(() {
        _currentStepIndex++;
        // Chỉ áp flash mặc định của bước mới khi người dùng chưa tự chọn.
        if (!_userFlashOverride) {
          _flashOn = _stepsConfig[_currentStepIndex]['flashDefault'];
        }
      });
      _applyFlash();
    } else {
      _showOcrConfirmationDialog();
    }
  }

  String _formatKm(double val) {
    final s = val.round().toString();
    final buf = StringBuffer();
    for (int i = 0; i < s.length; i++) {
      if (i > 0 && (s.length - i) % 3 == 0) buf.write('.');
      buf.write(s[i]);
    }
    return buf.toString();
  }

  void _showOcrConfirmationDialog() {
    final state = context.read<AppState>();
    final String taploPath = _capturedPhotos.isNotEmpty
        ? _capturedPhotos.last.imagePath
        : '';

    final TextEditingController kmCtrl = TextEditingController();
    bool userEditedKm = false;
    bool started = false;
    bool isScanning = true;
    String uploadedTaploUrl = '';
    double? aiOdoKm;
    double? previousKm;
    bool aiAnomaly = false;
    String aiAnomalyNote = '';
    String aiErrorText = '';

    double? parseManualKm() {
      final cleaned = kmCtrl.text
          .trim()
          .replaceAll(' ', '')
          .replaceAll('.', '')
          .replaceAll(',', '');
      if (cleaned.isEmpty) return null;
      final val = double.tryParse(cleaned);
      return (val != null && val > 0) ? val : null;
    }

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (dialogCtx, setDialogState) {
            Future<void> runAiOcr() async {
              if (taploPath.isEmpty) {
                if (dialogCtx.mounted) {
                  setDialogState(() {
                    isScanning = false;
                    aiOdoKm = null;
                    aiErrorText = 'Không tìm thấy ảnh Taplo vừa chụp.';
                  });
                }
                return;
              }
              if (dialogCtx.mounted) {
                setDialogState(() {
                  isScanning = true;
                  aiOdoKm = null;
                  aiErrorText = '';
                });
              }
              try {
                if (uploadedTaploUrl.isEmpty) {
                  final upRes = await AdminService.uploadImage(taploPath);
                  if (!dialogCtx.mounted) return;
                  if (upRes['success'] == true &&
                      (upRes['url'] ?? '').toString().trim().isNotEmpty) {
                    uploadedTaploUrl = upRes['url'].toString().trim();
                  } else {
                    setDialogState(() {
                      isScanning = false;
                      aiOdoKm = null;
                      aiErrorText =
                          'Chưa nhận diện tự động được lúc này. Bạn có thể tự nhập số km bên dưới.';
                    });
                    return;
                  }
                }

                final res = await AdminService.ocrTaploPhoto(
                  plateNumber: state.selectedPlate,
                  photoUrl: uploadedTaploUrl,
                  filename:
                      'taplo_${DateTime.now().millisecondsSinceEpoch}.jpg',
                  contextLabel: 'kiểm tra xe 5 ảnh đầu tuần (Thứ Bảy)',
                );
                if (!dialogCtx.mounted) return;
                if (res['success'] == true) {
                  final rawOdo = res['odo_km'];
                  final parsedOdo = rawOdo is num
                      ? rawOdo.toDouble()
                      : double.tryParse('${rawOdo ?? ''}');
                  final rawPrev = res['previous_km'];
                  final parsedPrev = rawPrev is num
                      ? rawPrev.toDouble()
                      : double.tryParse('${rawPrev ?? ''}');
                  final bool readable =
                      res['readable'] == true &&
                      parsedOdo != null &&
                      parsedOdo > 0;

                  setDialogState(() {
                    isScanning = false;
                    aiOdoKm = readable ? parsedOdo : null;
                    previousKm = parsedPrev;
                    aiAnomaly = res['anomaly'] == true;
                    aiAnomalyNote = '${res['anomaly_note'] ?? ''}'.trim();
                    if (readable) {
                      aiErrorText = '';
                      if (!userEditedKm || kmCtrl.text.trim().isEmpty) {
                        kmCtrl.text = parsedOdo.round().toString();
                      }
                    } else {
                      aiErrorText = aiAnomalyNote.isNotEmpty
                          ? '$aiAnomalyNote Bạn có thể tự nhập số km bên dưới.'
                          : 'Chưa nhận diện rõ số km từ ảnh. Bạn có thể tự nhập tay hoặc chụp lại Taplo.';
                    }
                  });
                } else {
                  setDialogState(() {
                    isScanning = false;
                    aiOdoKm = null;
                    aiErrorText =
                        'Chưa nhận diện tự động được số km. Bạn có thể tự nhập tay bên dưới.';
                  });
                }
              } catch (_) {
                if (!dialogCtx.mounted) return;
                setDialogState(() {
                  isScanning = false;
                  aiOdoKm = null;
                  aiErrorText =
                      'Chưa nhận diện tự động được số km. Bạn có thể tự nhập tay bên dưới.';
                });
              }
            }

            if (!started) {
              started = true;
              WidgetsBinding.instance.addPostFrameCallback((_) => runAiOcr());
            }

            final double? manualKm = parseManualKm();
            final double? effectiveKm = manualKm ?? aiOdoKm;
            final bool canComplete = effectiveKm != null && effectiveKm > 0;
            final double? diffFromPrev =
                (effectiveKm != null && previousKm != null)
                ? (effectiveKm - previousKm!)
                : null;
            final bool isNegativeDiff = diffFromPrev != null && diffFromPrev < 0;

            return AlertDialog(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(4),
              ),
              title: Row(
                children: const [
                  Icon(Icons.speed, color: Colors.blueAccent),
                  SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      "Xác nhận đồng hồ Taplo",
                      style: TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 16.5,
                      ),
                    ),
                  ),
                ],
              ),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (taploPath.isNotEmpty)
                      Container(
                        width: double.infinity,
                        height: 150,
                        margin: const EdgeInsets.only(bottom: 10),
                        clipBehavior: Clip.antiAlias,
                        decoration: BoxDecoration(
                          color: Colors.black,
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(color: Colors.grey.shade300),
                        ),
                        child: Image.file(
                          File(taploPath),
                          fit: BoxFit.cover,
                        ),
                      ),
                    TextField(
                      key: const ValueKey('taplo_odo_manual_input'),
                      controller: kmCtrl,
                      keyboardType: TextInputType.number,
                      onChanged: (_) {
                        setDialogState(() {
                          userEditedKm = true;
                        });
                      },
                      decoration: InputDecoration(
                        labelText: "Số km đồng hồ Taplo (ODO) *",
                        hintText: "Nhập số km hiển thị trên đồng hồ",
                        prefixIcon: const Icon(Icons.speed_outlined, size: 18),
                        suffixText: "km",
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(4),
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                    if (isScanning)
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 8,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.blue.shade50,
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(color: Colors.blue.shade200),
                        ),
                        child: Row(
                          children: [
                            SizedBox(
                              width: 15,
                              height: 15,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.blue.shade800,
                              ),
                            ),
                            const SizedBox(width: 10),
                            const Expanded(
                              child: Text(
                                "Đang tự động đọc số km từ ảnh (bạn có thể nhập tay ngay)...",
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                          ],
                        ),
                      )
                    else if (aiOdoKm == null && aiErrorText.isNotEmpty)
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: Colors.amber.shade50,
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(color: Colors.amber.shade300),
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            Expanded(
                              child: Text(
                                aiErrorText,
                                style: TextStyle(
                                  fontSize: 12,
                                  color: Colors.amber.shade900,
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            OutlinedButton(
                              style: OutlinedButton.styleFrom(
                                foregroundColor: Colors.blue.shade800,
                                side: BorderSide(color: Colors.blue.shade300),
                                minimumSize: const Size(0, 30),
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                ),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(4),
                                ),
                              ),
                              onPressed: runAiOcr,
                              child: const Text(
                                "Đọc lại",
                                style: TextStyle(fontSize: 11.5),
                              ),
                            ),
                          ],
                        ),
                      ),
                    if (!isScanning && previousKm != null) ...[
                      const SizedBox(height: 10),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: (isNegativeDiff || aiAnomaly)
                              ? Colors.amber.shade50
                              : Colors.green.shade50,
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(
                            color: (isNegativeDiff || aiAnomaly)
                                ? Colors.amber.shade700
                                : Colors.green.shade400,
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              "Mốc ODO gần nhất trước đó: ${_formatKm(previousKm!)} km",
                              style: const TextStyle(fontSize: 12.5),
                            ),
                            if (diffFromPrev != null)
                              Text(
                                "Chênh lệch: ${diffFromPrev >= 0 ? '+' : ''}${diffFromPrev.toStringAsFixed(0)} km",
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.bold,
                                  color: isNegativeDiff
                                      ? Colors.red.shade800
                                      : Colors.green.shade800,
                                ),
                              ),
                            if (aiAnomaly && aiAnomalyNote.isNotEmpty)
                              Padding(
                                padding: const EdgeInsets.only(top: 4),
                                child: Text(
                                  "Lưu ý: $aiAnomalyNote",
                                  style: TextStyle(
                                    color: Colors.red.shade800,
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              actions: [
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.orange.shade900,
                    side: BorderSide(color: Colors.orange.shade400),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(4),
                    ),
                  ),
                  onPressed: () {
                    // Xóa ảnh bước 5 vừa chụp để tài xế chụp lại ngay đồng hồ Taplo
                    if (_capturedPhotos.length >= 5) {
                      _capturedPhotos.removeLast();
                    }
                    Navigator.of(ctx).pop();
                    if (mounted) {
                      setState(() => _currentStepIndex = 4);
                    }
                  },
                  icon: const Icon(Icons.camera_alt_outlined, size: 16),
                  label: const Text("Chụp lại Taplo"),
                ),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.blue.shade800,
                    foregroundColor: Colors.white,
                    elevation: 0,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(4),
                    ),
                  ),
                  onPressed: !canComplete
                      ? null
                      : () async {
                          final double finalKm = effectiveKm;
                          final double ocrKmVal = aiOdoKm ?? finalKm;
                          final bool kmFlagged = isNegativeDiff || aiAnomaly;
                          final rootNavigator = Navigator.of(context);
                          final messenger = ScaffoldMessenger.of(context);

                          Navigator.of(ctx).pop(); // Đóng dialog xác nhận km

                          // Hiển thị dialog tiến trình tải 5 ảnh lên máy chủ
                          bool loadingDialogClosed = false;
                          void closeLoadingDialog() {
                            if (!loadingDialogClosed) {
                              loadingDialogClosed = true;
                              if (rootNavigator.canPop()) {
                                rootNavigator.pop();
                              }
                            }
                          }

                          showDialog(
                            context: context,
                            barrierDismissible: false,
                            builder: (loadCtx) => const PopScope(
                              canPop: false,
                              child: CenterLoadingBox(
                                message: 'Đang tải 5 ảnh lên máy chủ...',
                              ),
                            ),
                          );

                          Map<String, dynamic> submitRes = {
                            'success': false,
                            'message':
                                'Không thể gửi phiếu kiểm tra 5 ảnh. Vui lòng thử lại.',
                          };
                          try {
                            // Tải song song các ảnh chưa upload (có thử lại 1 lần nếu mạng chập chờn)
                            final uploadFutures = <Future<String>>[];
                            for (int i = 0; i < _capturedPhotos.length; i++) {
                              if (i == 4 && uploadedTaploUrl.isNotEmpty) {
                                uploadFutures.add(Future.value(uploadedTaploUrl));
                                continue;
                              }
                              final localPath = _capturedPhotos[i].imagePath;
                              uploadFutures.add(() async {
                                if (localPath.isEmpty) return '';
                                for (int attempt = 0; attempt < 2; attempt++) {
                                  try {
                                    final upRes =
                                        await AdminService.uploadImage(localPath);
                                    if (upRes['success'] == true &&
                                        (upRes['url'] ?? '')
                                            .toString()
                                            .trim()
                                            .isNotEmpty) {
                                      return upRes['url'].toString().trim();
                                    }
                                  } catch (_) {}
                                }
                                return localPath;
                              }());
                            }
                            final List<String> serverUrls =
                                await Future.wait(uploadFutures);

                            // Chu kỳ Thứ Bảy hàng tuần: ghi nhận lượt chụp về đúng
                            // ngày mở phiên Thứ Bảy của tuần hiện tại
                            final DateTime nowForCycle = DateTime.now();
                            final int daysSinceSaturday =
                                (nowForCycle.weekday - DateTime.saturday) % 7;
                            final DateTime cycleSaturday = DateTime(
                              nowForCycle.year,
                              nowForCycle.month,
                              nowForCycle.day - daysSinceSaturday,
                            );
                            final String todayStr =
                                "${cycleSaturday.year.toString().padLeft(4, '0')}-${cycleSaturday.month.toString().padLeft(2, '0')}-${cycleSaturday.day.toString().padLeft(2, '0')}";
                            final String img1 =
                                serverUrls.isNotEmpty ? serverUrls[0] : '';
                            final String img2 =
                                serverUrls.length > 1 ? serverUrls[1] : '';
                            final String img3 =
                                serverUrls.length > 2 ? serverUrls[2] : '';
                            final String img4 =
                                serverUrls.length > 3 ? serverUrls[3] : '';
                            final String img5 = serverUrls.length > 4
                                ? serverUrls[4]
                                : uploadedTaploUrl;

                            submitRes = await AdminService.submitInspection(
                              checkDate: todayStr,
                              plateNumber: state.selectedPlate,
                              imgFront: img1,
                              imgRear: img2,
                              imgLeft: img3,
                              imgRight: img4,
                              imgDashboard: img5,
                              gpsLat: _capturedPhotos.last.latitude,
                              gpsLng: _capturedPhotos.last.longitude,
                              gpsAccuracy: _capturedPhotos.last.accuracy,
                              deviceId: "DEV-ANDROID-DRIVER",
                              kmOcr: ocrKmVal,
                              kmConfirmed: finalKm,
                              photoGps: [
                                for (int i = 0; i < _capturedPhotos.length; i++)
                                  {
                                    'step': i + 1,
                                    'name': _capturedPhotos[i].stepName,
                                    'lat': _capturedPhotos[i].latitude,
                                    'lng': _capturedPhotos[i].longitude,
                                    'accuracy': _capturedPhotos[i].accuracy,
                                    'captured_at': _capturedPhotos[i]
                                        .timestamp
                                        .toIso8601String(),
                                  },
                              ],
                            );
                          } catch (e) {
                            submitRes = {
                              'success': false,
                              'message': 'Lỗi khi tải ảnh lên máy chủ: $e',
                            };
                          } finally {
                            closeLoadingDialog();
                          }

                          if (submitRes['success'] != true) {
                            if (mounted) {
                              messenger.showSnackBar(
                                SnackBar(
                                  backgroundColor: Colors.red.shade700,
                                  content: Text(
                                    '${submitRes['message'] ?? 'Không thể gửi phiếu kiểm tra 5 ảnh. Vui lòng kiểm tra lại và thử lại.'}',
                                  ),
                                ),
                              );
                              if (_capturedPhotos.length >= 5) {
                                _capturedPhotos.removeLast();
                              }
                              setState(() => _currentStepIndex = 4);
                            }
                            return;
                          }

                          state.completeDailyInspection(
                            photos: _capturedPhotos,
                            ocrKm: ocrKmVal,
                            confirmedKm: finalKm,
                            isKmFlagged: kmFlagged,
                          );

                          if (mounted) {
                            rootNavigator.pop(); // Đóng camera screen
                            messenger.showSnackBar(
                              SnackBar(
                                backgroundColor: Colors.blue.shade800,
                                content: Text(
                                  "Đã gửi đủ 5 ảnh (ODO: ${_formatKm(finalKm)} km)! Đang chờ Điều phối viên kiểm tra và duyệt chuyến.",
                                ),
                              ),
                            );
                          }
                        },
                  child: const Text(
                    "Hoàn tất kiểm tra",
                    style: TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ],
            );
          },
        );
      },
    ).whenComplete(kmCtrl.dispose);
  }

  Widget _buildCameraPreview() {
    final controller = _cameraController;
    if (_isCameraReady && controller != null && controller.value.isInitialized) {
      // Phủ kín khung hình, giữ đúng tỉ lệ ống kính
      return ClipRect(
        child: FittedBox(
          fit: BoxFit.cover,
          child: SizedBox(
            width: controller.value.previewSize?.height ?? 1080,
            height: controller.value.previewSize?.width ?? 1920,
            child: CameraPreview(controller),
          ),
        ),
      );
    }

    String message;
    Widget? action;
    switch (_permissionState) {
      case 'denied':
        message = "Ứng dụng chưa được cấp quyền Camera.\nVui lòng cho phép để chụp ảnh kiểm tra xe.";
        action = _buildPermissionButton("Cấp quyền Camera", _requestPermissionAndInitCamera);
        break;
      case 'permanentlyDenied':
        message = "Quyền Camera đã bị từ chối.\nVui lòng mở Cài đặt và bật quyền Camera cho ứng dụng.";
        action = _buildPermissionButton("Mở Cài đặt", () => openAppSettings());
        break;
      case 'noCamera':
        message = "Không tìm thấy camera trên thiết bị này.";
        break;
      case 'error':
        message = "Không khởi động được camera.";
        action = _buildPermissionButton("Thử lại", _requestPermissionAndInitCamera);
        break;
      default:
        message = "Đang khởi động camera...";
    }
    return Container(
      color: Colors.black,
      alignment: Alignment.center,
      padding: const EdgeInsets.symmetric(horizontal: 32),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_permissionState == 'checking')
            const CircularProgressIndicator(color: Colors.white70)
          else
            const Icon(Icons.no_photography_outlined, size: 56, color: Colors.white54),
          const SizedBox(height: 14),
          Text(message, textAlign: TextAlign.center, style: const TextStyle(color: Colors.white70, fontSize: 13.5, height: 1.4)),
          if (action != null) ...[const SizedBox(height: 16), action],
        ],
      ),
    );
  }

  Widget _buildPermissionButton(String label, VoidCallback onPressed) {
    return ElevatedButton(
      style: ElevatedButton.styleFrom(
        backgroundColor: Colors.blue.shade800,
        foregroundColor: Colors.white,
        minimumSize: const Size(64, 44),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
      ),
      onPressed: onPressed,
      child: Text(label, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.bold)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final currentConfig = _stepsConfig[_currentStepIndex];

    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        elevation: 0,
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(currentConfig['title'], style: const TextStyle(fontSize: 17, color: Colors.white)),
            Text(
              "Xe: ${state.selectedPlate} (${state.selectedVehicleType.name.toUpperCase()})",
              style: const TextStyle(fontSize: 12, color: Colors.grey),
            ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: "Bật/Tắt Flash",
            icon: Icon(
              _flashOn ? Icons.flash_on : Icons.flash_off,
              color: _flashOn ? Colors.yellowAccent : Colors.white,
            ),
            onPressed: () {
              setState(() {
                _flashOn = !_flashOn;
                _userFlashOverride = true;
              });
              _applyFlash();
            },
          ),
          IconButton(
            tooltip: "Báo hỏng khẩn cấp",
            icon: const Icon(Icons.warning_amber_rounded, color: Colors.deepOrangeAccent),
            onPressed: _openBreakdownDialog,
          ),
        ],
      ),
      body: Stack(
        children: [
          // Ống kính camera thật (xem trước trực tiếp)
          Positioned.fill(child: _buildCameraPreview()),

          // Hướng dẫn góc chụp
          Positioned(
            top: 12,
            left: 20,
            right: 20,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: Colors.black.withOpacity(0.7),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: Colors.amberAccent.withOpacity(0.5)),
              ),
              child: Text(
                currentConfig['guide'],
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white, fontSize: 13),
              ),
            ),
          ),

          // Cụm dưới cùng: Watermark (Biển số, Giờ, GPS) + thanh nút chụp
          // xếp dọc để watermark luôn nằm trong dải tối BÊN DƯỚI khung ngắm,
          // không đè lên viền vàng hay hình mẫu xe nữa
          Positioned(
            bottom: 20,
            left: 0,
            right: 0,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(left: 20),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(
                      color: Colors.black.withOpacity(0.65),
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(color: Colors.white24),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text("Biển số: ${state.selectedPlate} | TX: ${state.currentDriverId}",
                            style: const TextStyle(color: Colors.yellowAccent, fontSize: 11, fontWeight: FontWeight.bold)),
                        const SizedBox(height: 2),
                        Text("Giờ: ${DateTime.now().toLocal().toString().substring(0, 19)} (UTC+7)",
                            style: const TextStyle(color: Colors.white70, fontSize: 10)),
                        Text(
                            _lastGpsFix != null
                                ? "GPS: ${_lastGpsFix!.display} | DEV-VIVO-Y21-9982"
                                : (_isLocating
                                    ? "GPS: đang lấy tọa độ..."
                                    : "GPS: ${_gpsErrorMessage ?? 'chưa có tọa độ'}"),
                            style: TextStyle(
                                color: _lastGpsFix != null ? Colors.white70 : Colors.orangeAccent,
                                fontSize: 9)),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
              children: [
                // Số bước
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: const BoxDecoration(
                    color: Colors.black54,
                    shape: BoxShape.circle,
                  ),
                  child: Text(
                    "${_currentStepIndex + 1}/5",
                    style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 15),
                  ),
                ),

                // Nút chụp tròn
                GestureDetector(
                  onTap: _isCameraReady && !_isCapturing ? _takePicture : null,
                  child: Container(
                    width: 76,
                    height: 76,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(color: Colors.white, width: 4),
                      color: Colors.white.withOpacity(0.2),
                    ),
                    child: Center(
                      child: Container(
                        width: 58,
                        height: 58,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: _isCameraReady ? Colors.white : Colors.white24,
                        ),
                        child: null,
                      ),
                    ),
                  ),
                ),

                // Nút Báo hỏng nhanh
                IconButton(
                  onPressed: _openBreakdownDialog,
                  icon: const Icon(Icons.build, color: Colors.orangeAccent, size: 28),
                ),
              ],
            ),
              ],
            ),
          ),
          if (_isCapturing)
            const Positioned.fill(
              child: ColoredBox(
                color: Color(0x40000000),
                child: CenterLoadingBox(message: 'Đang chụp ảnh...'),
              ),
            ),
        ],
      ),
    );
  }
}
