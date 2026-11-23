import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:provider/provider.dart';
import '../models/breakdown_model.dart';
import '../services/admin_service.dart';
import '../services/app_state.dart';
import '../services/gps_service.dart';

class BreakdownDialog extends StatefulWidget {
  const BreakdownDialog({super.key});

  @override
  State<BreakdownDialog> createState() => _BreakdownDialogState();
}

class _BreakdownDialogState extends State<BreakdownDialog> {
  BreakdownCategory _selectedCat = BreakdownCategory.tire;
  final TextEditingController _descController = TextEditingController();

  Uint8List? _photoBytes;
  String? _photoLocalPath;
  String _photoFilename = 'breakdown.jpg';
  bool _isCapturing = false;
  bool _isSubmitting = false;
  bool _cameraPermanentlyDenied = false;
  String _errorText = '';

  @override
  void dispose() {
    _descController.dispose();
    super.dispose();
  }

  bool get _isMobilePlatform => Platform.isAndroid || Platform.isIOS;

  Future<void> _captureScenePhoto() async {
    if (_isCapturing || _isSubmitting) return;
    setState(() {
      _isCapturing = true;
      _errorText = '';
      _cameraPermanentlyDenied = false;
    });

    try {
      if (_isMobilePlatform) {
        final perm = await Permission.camera.request();
        if (!mounted) return;
        if (perm.isPermanentlyDenied || perm.isRestricted) {
          setState(() {
            _isCapturing = false;
            _cameraPermanentlyDenied = true;
            _errorText =
                'Ứng dụng chưa được cấp quyền Camera. Vui lòng mở Cài đặt để bật quyền Camera.';
          });
          return;
        }
        if (!perm.isGranted && !perm.isLimited) {
          setState(() {
            _isCapturing = false;
            _errorText = 'Bạn cần cấp quyền Camera để chụp ảnh hiện trường sự cố.';
          });
          return;
        }

        final picker = ImagePicker();
        final XFile? photo = await picker.pickImage(
          source: ImageSource.camera,
          imageQuality: 82,
          maxWidth: 1600,
        );
        if (!mounted) return;
        if (photo == null) {
          setState(() => _isCapturing = false);
          return;
        }
        final bytes = await photo.readAsBytes();
        if (!mounted) return;
        setState(() {
          _photoBytes = bytes;
          _photoLocalPath = photo.path;
          _photoFilename = photo.name.isNotEmpty
              ? photo.name
              : 'bh_${DateTime.now().millisecondsSinceEpoch}.jpg';
          _isCapturing = false;
          _errorText = '';
        });
      } else {
        // Trên máy tính (Linux/Windows/macOS): cho phép chọn tệp ảnh hiện trường
        final picked = await FilePicker.platform.pickFiles(
          type: FileType.image,
          withData: true,
        );
        if (!mounted) return;
        if (picked == null || picked.files.isEmpty) {
          setState(() => _isCapturing = false);
          return;
        }
        final file = picked.files.first;
        Uint8List? bytes = file.bytes;
        if (bytes == null && file.path != null && file.path!.isNotEmpty) {
          bytes = await File(file.path!).readAsBytes();
        }
        if (!mounted) return;
        if (bytes == null || bytes.isEmpty) {
          setState(() {
            _isCapturing = false;
            _errorText = 'Không đọc được dữ liệu ảnh đã chọn. Vui lòng thử lại.';
          });
          return;
        }
        setState(() {
          _photoBytes = bytes;
          _photoLocalPath = file.path;
          _photoFilename = file.name.isNotEmpty
              ? file.name
              : 'bh_${DateTime.now().millisecondsSinceEpoch}.jpg';
          _isCapturing = false;
          _errorText = '';
        });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isCapturing = false;
        _errorText = 'Không thể mở camera chụp ảnh hiện trường: $e';
      });
    }
  }

  Future<void> _submitBreakdown() async {
    if (_isSubmitting || _isCapturing) return;
    final desc = _descController.text.trim();
    if (_photoBytes == null || _photoBytes!.isEmpty) {
      setState(() {
        _errorText = 'Vui lòng chụp ảnh hiện trường sự cố trước khi gửi báo hỏng.';
      });
      return;
    }
    if (desc.isEmpty) {
      setState(() {
        _errorText = 'Vui lòng nhập mô tả chi tiết sự cố.';
      });
      return;
    }

    setState(() {
      _isSubmitting = true;
      _errorText = '';
    });

    final state = context.read<AppState>();
    String savedPhotoRef =
        _photoLocalPath ?? 'bh_${DateTime.now().millisecondsSinceEpoch}.jpg';

    try {
      final uploadRes = await AdminService.uploadImageBytes(
        _photoBytes!,
        _photoFilename,
      );
      if (uploadRes['success'] == true &&
          (uploadRes['url'] ?? '').toString().trim().isNotEmpty) {
        savedPhotoRef = uploadRes['url'].toString().trim();
      }

      // Nếu xe đang có đơn hàng chạy dở, đính kèm luôn ảnh báo hỏng & tọa độ GPS lên đơn hàng trên máy chủ
      final activeOrderId = state.currentTrip?.orderId;
      if (activeOrderId != null) {
        GpsFix? gps;
        try {
          gps = await GpsService.getCurrentFix().timeout(
            const Duration(seconds: 4),
          );
        } catch (_) {}

        final b64 = 'data:image/jpeg;base64,${base64Encode(_photoBytes!)}';
        final attachRes = await AdminService.submitOrderAttachment(
          orderId: activeOrderId,
          photoType: 'breakdown',
          photoBase64: b64,
          note: '[${_selectedCat.displayName}] $desc',
          gpsLat: gps?.lat,
          gpsLng: gps?.lng,
          gpsAccuracy: gps?.accuracy,
          gpsCapturedAt: gps?.capturedAt.toIso8601String(),
        );
        if (attachRes != null && !attachRes.containsKey('_error')) {
          final remoteUrl = (attachRes['breakdown_photo_url'] ?? '')
              .toString()
              .trim();
          if (remoteUrl.isNotEmpty) {
            savedPhotoRef = remoteUrl;
          }
          if (state.currentTrip != null) {
            state.currentTrip!.hasBreakdown = true;
            state.currentTrip!.breakdownReason =
                '[${_selectedCat.displayName}] $desc';
            state.currentTrip!.breakdownPhotoUrl = savedPhotoRef;
          }
        }
      }
      // Lưu bản ghi báo hỏng & cập nhật trạng thái phương tiện sang 'maintenance' (Báo hỏng) trên máy chủ
      if (state.selectedPlate.trim().isNotEmpty) {
        final bhRes = await AdminService.reportVehicleBreakdown(
          plateNumber: state.selectedPlate,
          category: _selectedCat.displayName,
          photoUrl: savedPhotoRef,
          description: desc,
        );
        if (bhRes['success'] != true) {
          // Dự phòng gọi thẳng cập nhật trạng thái xe sang 'maintenance'
          await AdminService.updateVehicle(state.selectedPlate, {
            'status': 'maintenance',
          });
        }
      }
    } catch (_) {
      // Giữ fallback cục bộ khi mất mạng tạm thời để không chặn tài xế gửi báo hỏng
    }

    if (!mounted) return;
    state.addBreakdownReport(_selectedCat, savedPhotoRef, desc);
    Navigator.of(context).pop(true);
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        backgroundColor: Colors.redAccent,
        content: Text(
          "Đã gửi Báo hỏng! Trạng thái xe đã chuyển sang Báo hỏng. Bấm nút 'Chạy lại' khi xe hoạt động trở lại.",
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final sizeKb = _photoBytes != null
        ? (_photoBytes!.length / 1024).toStringAsFixed(0)
        : null;

    return AlertDialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
      title: Row(
        children: const [
          Icon(Icons.warning_amber_rounded, color: Colors.deepOrange),
          SizedBox(width: 8),
          Expanded(
            child: Text(
              "Báo hỏng xe đột xuất",
              style: TextStyle(fontWeight: FontWeight.bold, fontSize: 17),
            ),
          ),
        ],
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              "Chọn hạng mục gặp sự cố:",
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 6),
            DropdownButtonFormField<BreakdownCategory>(
              initialValue: _selectedCat,
              isExpanded: true,
              decoration: InputDecoration(
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(4),
                ),
              ),
              items: BreakdownCategory.values.map((cat) {
                return DropdownMenuItem(
                  value: cat,
                  child: Text(cat.displayName),
                );
              }).toList(),
              onChanged: _isSubmitting
                  ? null
                  : (val) {
                      if (val != null) setState(() => _selectedCat = val);
                    },
            ),
            const SizedBox(height: 14),
            const Text(
              "Mô tả chi tiết sự cố:",
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 6),
            TextField(
              controller: _descController,
              enabled: !_isSubmitting,
              maxLines: 3,
              decoration: InputDecoration(
                hintText:
                    "Ví dụ: Lốp sau nứt rách sâu hoặc van bồn xả bị nghẹt rò rỉ...",
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(4),
                ),
              ),
            ),
            const SizedBox(height: 14),
            const Text(
              "Ảnh chụp hiện trường / cận cảnh:",
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 6),
            Material(
              color: Colors.transparent,
              child: InkWell(
                borderRadius: BorderRadius.circular(4),
                onTap: (_isCapturing || _isSubmitting)
                    ? null
                    : _captureScenePhoto,
                child: Container(
                  height: _photoBytes != null ? 175 : 120,
                  width: double.infinity,
                  clipBehavior: Clip.antiAlias,
                  decoration: BoxDecoration(
                    color: _photoBytes != null
                        ? Colors.green.withValues(alpha: 0.06)
                        : Colors.grey.withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(
                      color: _photoBytes != null
                          ? Colors.green.shade600
                          : Colors.grey.shade400,
                      width: _photoBytes != null ? 1.5 : 1,
                    ),
                  ),
                  child: _isCapturing
                      ? const Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            SizedBox(
                              width: 24,
                              height: 24,
                              child: CircularProgressIndicator(strokeWidth: 2.5),
                            ),
                            SizedBox(height: 8),
                            Text(
                              "Đang mở camera chụp ảnh...",
                              style: TextStyle(
                                color: Colors.black87,
                                fontSize: 13,
                              ),
                            ),
                          ],
                        )
                      : _photoBytes != null
                      ? Stack(
                          fit: StackFit.expand,
                          children: [
                            Image.memory(_photoBytes!, fit: BoxFit.cover),
                            Positioned(
                              top: 6,
                              left: 6,
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 3,
                                ),
                                decoration: BoxDecoration(
                                  color: Colors.green.shade700.withValues(
                                    alpha: 0.9,
                                  ),
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: Text(
                                  "Đã chụp ($sizeKb KB)",
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ),
                            ),
                            Positioned(
                              bottom: 6,
                              right: 6,
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 5,
                                ),
                                decoration: BoxDecoration(
                                  color: Colors.black.withValues(alpha: 0.72),
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: const Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      Icons.camera_alt,
                                      color: Colors.white,
                                      size: 14,
                                    ),
                                    SizedBox(width: 4),
                                    Text(
                                      "Chụp lại",
                                      style: TextStyle(
                                        color: Colors.white,
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        )
                      : Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(
                              Icons.camera_alt_outlined,
                              color: Colors.deepOrange.shade700,
                              size: 32,
                            ),
                            const SizedBox(height: 6),
                            Text(
                              "Bấm để chụp ảnh hiện trường",
                              style: TextStyle(
                                color: Colors.deepOrange.shade800,
                                fontSize: 13.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            if (!_isMobilePlatform) ...[
                              const SizedBox(height: 2),
                              Text(
                                "(Chọn tệp ảnh sự cố trên máy tính)",
                                style: TextStyle(
                                  color: Colors.grey.shade600,
                                  fontSize: 11.5,
                                ),
                              ),
                            ],
                          ],
                        ),
                ),
              ),
            ),
            if (_errorText.isNotEmpty) ...[
              const SizedBox(height: 8),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: Colors.red.shade50,
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: Colors.red.shade300),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _errorText,
                      style: TextStyle(
                        color: Colors.red.shade900,
                        fontSize: 12.5,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    if (_cameraPermanentlyDenied) ...[
                      const SizedBox(height: 6),
                      OutlinedButton(
                        style: OutlinedButton.styleFrom(
                          foregroundColor: Colors.red.shade800,
                          side: BorderSide(color: Colors.red.shade400),
                          minimumSize: const Size(0, 32),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(4),
                          ),
                        ),
                        onPressed: openAppSettings,
                        child: const Text(
                          "Mở Cài đặt quyền Camera",
                          style: TextStyle(fontSize: 12),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
            const SizedBox(height: 8),
            const Text(
              "* Sau khi gửi Báo hỏng, trạng thái xe sẽ chuyển sang Báo hỏng và nút 'Báo hỏng' sẽ đổi thành nút 'Chạy lại' để tài xế kích hoạt xe chạy lại khi khắc phục xong.",
              style: TextStyle(
                color: Colors.redAccent,
                fontSize: 12,
                fontStyle: FontStyle.italic,
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _isSubmitting ? null : () => Navigator.of(context).pop(),
          child: const Text(
            "Hủy bỏ",
            style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
          ),
        ),
        ElevatedButton.icon(
          style: ElevatedButton.styleFrom(
            backgroundColor: Colors.deepOrange,
            foregroundColor: Colors.white,
            elevation: 0,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(4),
            ),
          ),
          onPressed: (_isSubmitting || _isCapturing) ? null : _submitBreakdown,
          icon: _isSubmitting
              ? const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: Colors.white,
                  ),
                )
              : const Icon(Icons.send, size: 15),
          label: Text(
            _isSubmitting ? "Đang gửi..." : "Gửi Báo hỏng",
            style: const TextStyle(
              color: Colors.white,
              fontSize: 13.5,
              fontWeight: FontWeight.bold,
            ),
          ),
        ),
      ],
    );
  }
}
