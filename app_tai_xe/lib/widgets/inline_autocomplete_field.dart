import 'dart:async';

import 'package:flutter/material.dart';

/// Ô nhập autocomplete hiển thị panel gợi ý nổi đè lên layout bằng
/// [OverlayEntry] + [CompositedTransformTarget]/[CompositedTransformFollower]
/// do chính widget tự quản lý vòng đời (không dùng `Autocomplete`/`OverlayPortal`).
///
/// Toàn bộ overlay được gỡ ngay trong [deactivate] và [dispose] để khi dialog
/// đóng giữa lúc danh sách gợi ý đang mở sẽ không gặp lỗi `_dependents.isEmpty`.
class InlineAutocompleteOption {
  final String value;
  final String title;
  final String sub;
  final Map<String, Object?> badge;
  final IconData? icon;
  final Map<String, dynamic> raw;

  const InlineAutocompleteOption({
    required this.value,
    this.title = '',
    this.sub = '',
    this.badge = const {},
    this.icon,
    this.raw = const {},
  });
}

class InlineAutocompleteField extends StatefulWidget {
  final TextEditingController controller;
  final String label;
  final String? hintText;
  final bool isRequired;
  final IconData prefixIcon;
  final List<InlineAutocompleteOption> options;
  final int maxOptions;
  final void Function(InlineAutocompleteOption option)? onOptionSelected;
  final void Function(String text)? onChanged;
  final Widget? suffix;
  final Widget? helperBelow;
  final bool showSuggestionsOnFocus;
  final FocusNode? focusNode;
  final bool enabled;
  final bool showLabel;

  const InlineAutocompleteField({
    super.key,
    required this.controller,
    required this.label,
    this.hintText,
    this.isRequired = false,
    this.prefixIcon = Icons.search,
    required this.options,
    this.maxOptions = 8,
    this.onOptionSelected,
    this.onChanged,
    this.suffix,
    this.helperBelow,
    this.showSuggestionsOnFocus = true,
    this.focusNode,
    this.enabled = true,
    this.showLabel = true,
  });

  @override
  State<InlineAutocompleteField> createState() =>
      _InlineAutocompleteFieldState();
}

class _InlineAutocompleteFieldState extends State<InlineAutocompleteField> {
  final LayerLink _layerLink = LayerLink();
  final GlobalKey _fieldKey = GlobalKey();
  final Object _tapRegionGroup = Object();
  late final FocusNode _ownFocus = FocusNode();

  OverlayEntry? _overlayEntry;
  bool _open = false;
  bool _syncScheduled = false;
  String _lastSynced = '';
  Timer? _debounce;
  Timer? _blurTimer;

  FocusNode get _effectiveFocus => widget.focusNode ?? _ownFocus;

  @override
  void initState() {
    super.initState();
    _effectiveFocus.addListener(_onFocusChanged);
    widget.controller.addListener(_onControllerChanged);
    _lastSynced = widget.controller.text;
  }

  @override
  void didUpdateWidget(covariant InlineAutocompleteField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.focusNode != widget.focusNode) {
      oldWidget.focusNode?.removeListener(_onFocusChanged);
      _effectiveFocus.addListener(_onFocusChanged);
    }
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onControllerChanged);
      widget.controller.addListener(_onControllerChanged);
      _lastSynced = widget.controller.text;
    } else if (widget.controller.text != _lastSynced) {
      _lastSynced = widget.controller.text;
      if (_open && !_effectiveFocus.hasFocus) {
        _open = false;
      }
    }
    if (!widget.enabled && _open) {
      _open = false;
    }
    _scheduleOverlaySync();
  }

  void _onFocusChanged() {
    if (!mounted) return;
    _blurTimer?.cancel();
    if (_effectiveFocus.hasFocus) {
      if (widget.showSuggestionsOnFocus && widget.enabled) {
        _open = true;
        _scheduleOverlaySync();
      }
    } else {
      // Trì hoãn đóng gợi ý để thao tác click chuột trên danh sách kịp hoàn tất.
      _blurTimer = Timer(const Duration(milliseconds: 200), () {
        if (!mounted || _effectiveFocus.hasFocus) return;
        _open = false;
        _removeOverlay();
      });
    }
  }

  void _onControllerChanged() {
    final text = widget.controller.text;
    if (text == _lastSynced) return;
    _lastSynced = text;
    if (mounted) {
      if (_effectiveFocus.hasFocus && widget.enabled) {
        _open = true;
      }
      _scheduleOverlaySync();
    }
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 250), () {
      if (mounted) widget.onChanged?.call(text);
    });
  }

  List<InlineAutocompleteOption> get _filtered {
    final q = widget.controller.text.trim().toLowerCase();
    final List<InlineAutocompleteOption> src = List.of(widget.options);
    if (q.isEmpty) {
      return src.take(widget.maxOptions).toList();
    }
    final matched = src
        .where(
          (o) =>
              o.value.toLowerCase().contains(q) ||
              o.title.toLowerCase().contains(q) ||
              o.sub.toLowerCase().contains(q),
        )
        .toList();
    if (matched.isEmpty) return const [];
    return matched.take(widget.maxOptions).toList();
  }

  void _scheduleOverlaySync() {
    if (!mounted || _syncScheduled) return;
    _syncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _syncScheduled = false;
      if (!mounted) {
        _removeOverlay();
        return;
      }
      _syncOverlay();
    });
  }

  void _syncOverlay() {
    if (!mounted || !_open || !widget.enabled) {
      _removeOverlay();
      return;
    }
    final opts = _filtered;
    if (opts.isEmpty) {
      _removeOverlay();
      return;
    }
    final overlay = Overlay.maybeOf(context, rootOverlay: false);
    if (overlay == null) {
      _removeOverlay();
      return;
    }
    if (_overlayEntry == null) {
      _overlayEntry = OverlayEntry(builder: _buildOverlayEntry);
      overlay.insert(_overlayEntry!);
    } else {
      _overlayEntry!.markNeedsBuild();
    }
  }

  void _removeOverlay() {
    final entry = _overlayEntry;
    _overlayEntry = null;
    if (entry != null) {
      try {
        entry.remove();
      } catch (_) {}
    }
  }

  void _select(InlineAutocompleteOption o) {
    if (!_open) return;
    _debounce?.cancel();
    _blurTimer?.cancel();
    _open = false;
    _removeOverlay();
    _lastSynced = o.value;
    widget.controller
      ..text = o.value
      ..selection = TextSelection.collapsed(offset: o.value.length);
    widget.onOptionSelected?.call(o);
  }

  Widget _buildOverlayEntry(BuildContext overlayContext) {
    if (!mounted || !_open) return const SizedBox.shrink();
    final opts = _filtered;
    if (opts.isEmpty) return const SizedBox.shrink();

    final renderObject = _fieldKey.currentContext?.findRenderObject();
    if (renderObject is! RenderBox || !renderObject.hasSize) {
      return const SizedBox.shrink();
    }

    final double fieldWidth = renderObject.size.width;
    final double fieldHeight = renderObject.size.height;
    final Offset topLeft = renderObject.localToGlobal(Offset.zero);
    final overlayBox = Overlay.maybeOf(
      context,
      rootOverlay: false,
    )?.context.findRenderObject();
    final double screenHeight = overlayBox is RenderBox && overlayBox.hasSize
        ? overlayBox.size.height
        : MediaQuery.sizeOf(overlayContext).height;
    final double spaceBelow = screenHeight - (topLeft.dy + fieldHeight) - 12;
    final double spaceAbove = topLeft.dy - 12;
    final bool showAbove = spaceBelow < 180 && spaceAbove > spaceBelow;
    final double maxHeight = (showAbove ? spaceAbove : spaceBelow).clamp(
      120.0,
      230.0,
    );

    final theme = Theme.of(context);

    return Positioned(
      left: 0,
      top: 0,
      child: CompositedTransformFollower(
        link: _layerLink,
        showWhenUnlinked: false,
        targetAnchor: showAbove ? Alignment.topLeft : Alignment.bottomLeft,
        followerAnchor: showAbove ? Alignment.bottomLeft : Alignment.topLeft,
        offset: showAbove ? const Offset(0, -4) : const Offset(0, 4),
        child: TapRegion(
          groupId: _tapRegionGroup,
          child: SizedBox(
            width: fieldWidth,
            child: Theme(
              data: theme,
              child: Material(
                color: Colors.white,
                elevation: 6,
                shadowColor: const Color(0x33000000),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(4),
                  side: BorderSide(color: Colors.grey.shade300, width: 1),
                ),
                clipBehavior: Clip.antiAlias,
                child: ConstrainedBox(
                  constraints: BoxConstraints(maxHeight: maxHeight),
                  child: ListView.separated(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    shrinkWrap: true,
                    itemCount: opts.length,
                    separatorBuilder: (_, _) =>
                        Divider(height: 1, color: Colors.grey.shade200),
                    itemBuilder: (context, index) {
                      final o = opts[index];
                      final badge = o.badge;
                      final itemIcon = o.icon ?? widget.prefixIcon;
                      return InkWell(
                        canRequestFocus: false,
                        hoverColor: Colors.blue.shade50,
                        onTapDown: (_) => _select(o),
                        onTap: () => _select(o),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 8,
                          ),
                          child: Row(
                            children: [
                              Icon(
                                itemIcon,
                                size: 15,
                                color: Colors.blue.shade700,
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    if (o.title.isNotEmpty)
                                      Text(
                                        o.title,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          fontSize: 13,
                                          color: Colors.black87,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    if (o.value.isNotEmpty &&
                                        o.value != o.title &&
                                        o.sub.isEmpty &&
                                        !o.title.contains(o.value))
                                      Text(
                                        o.value,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          color: Colors.grey.shade600,
                                        ),
                                      ),
                                    if (o.sub.isNotEmpty)
                                      Text(
                                        o.sub,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          color: Colors.grey.shade600,
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                              if ((badge['text'] as String? ?? '')
                                  .isNotEmpty) ...[
                                const SizedBox(width: 8),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    color:
                                        badge['bg'] as Color? ??
                                        Colors.teal.shade50,
                                    borderRadius: BorderRadius.circular(4),
                                    border: Border.all(
                                      color:
                                          badge['border'] as Color? ??
                                          Colors.teal.shade200,
                                    ),
                                  ),
                                  child: Text(
                                    badge['text'] as String? ?? '',
                                    style: TextStyle(
                                      fontSize: 10.5,
                                      fontWeight: FontWeight.bold,
                                      color:
                                          badge['fg'] as Color? ??
                                          Colors.teal.shade800,
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  void deactivate() {
    _removeOverlay();
    super.deactivate();
  }

  @override
  void dispose() {
    _removeOverlay();
    _debounce?.cancel();
    _blurTimer?.cancel();
    widget.controller.removeListener(_onControllerChanged);
    _effectiveFocus.removeListener(_onFocusChanged);
    _ownFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (widget.showLabel)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Text(
              widget.isRequired ? '${widget.label} *' : widget.label,
              style: const TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: Color(0xFF1E293B),
              ),
            ),
          ),
        TapRegion(
          groupId: _tapRegionGroup,
          child: CompositedTransformTarget(
            link: _layerLink,
            child: TextField(
              key: _fieldKey,
              controller: widget.controller,
              focusNode: _effectiveFocus,
              enabled: widget.enabled,
              onTap: () {
                if (!widget.enabled) return;
                _open = true;
                _scheduleOverlaySync();
              },
              decoration: InputDecoration(
                isDense: true,
                hintText: widget.hintText,
                prefixIcon: Icon(widget.prefixIcon, size: 17),
                prefixIconConstraints: const BoxConstraints(
                  minWidth: 34,
                  minHeight: 0,
                ),
                suffixIcon: widget.suffix,
              ),
            ),
          ),
        ),
        if (widget.helperBelow != null) widget.helperBelow!,
      ],
    );
  }
}
