import 'package:flutter/material.dart';
import '../../models/remote_command.dart';

/// لوحة اللمس الذكية (Swipe Touchpad) للتنقل بالسحب والضغط على الشاشات الذكية
class TouchpadArea extends StatefulWidget {
  final void Function(RemoteKey key) onKeyTriggered;
  final Color accentColor;

  const TouchpadArea({
    super.key,
    required this.onKeyTriggered,
    required this.accentColor,
  });

  @override
  State<TouchpadArea> createState() => _TouchpadAreaState();
}

class _TouchpadAreaState extends State<TouchpadArea> {
  Offset _dragAccumulator = Offset.zero;
  Offset? _touchIndicator;
  static const double _swipeThreshold = 42.0;

  void _onPanStart(DragStartDetails details) {
    _dragAccumulator = Offset.zero;
    setState(() => _touchIndicator = details.localPosition);
  }

  void _onPanUpdate(DragUpdateDetails details) {
    setState(() => _touchIndicator = details.localPosition);
    _dragAccumulator += details.delta;

    if (_dragAccumulator.dx.abs() >= _swipeThreshold ||
        _dragAccumulator.dy.abs() >= _swipeThreshold) {
      if (_dragAccumulator.dx.abs() > _dragAccumulator.dy.abs()) {
        widget.onKeyTriggered(
          _dragAccumulator.dx > 0 ? RemoteKey.right : RemoteKey.left,
        );
      } else {
        widget.onKeyTriggered(
          _dragAccumulator.dy > 0 ? RemoteKey.down : RemoteKey.up,
        );
      }
      _dragAccumulator = Offset.zero;
    }
  }

  void _onPanEnd(DragEndDetails _) {
    setState(() => _touchIndicator = null);
    _dragAccumulator = Offset.zero;
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: () => widget.onKeyTriggered(RemoteKey.ok),
      onPanStart: _onPanStart,
      onPanUpdate: _onPanUpdate,
      onPanEnd: _onPanEnd,
      child: Container(
        height: 225,
        width: double.infinity,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(28),
          gradient: const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              Color(0xFF1A2133),
              Color(0xFF111622),
            ],
          ),
          border: Border.all(
            color: widget.accentColor.withAlpha(72),
            width: 1.4,
          ),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withAlpha(115),
              blurRadius: 16,
              offset: const Offset(0, 8),
            ),
          ],
        ),
        child: Stack(
          alignment: Alignment.center,
          children: [
            Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.touch_app_rounded,
                  size: 38,
                  color: widget.accentColor.withAlpha(166),
                ),
                const SizedBox(height: 10),
                Text(
                  'اسحب في أي اتجاه للتنقل • المس للضغط (OK)',
                  style: TextStyle(
                    color: Colors.white.withAlpha(140),
                    fontSize: 13,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ],
            ),
            if (_touchIndicator != null)
              Positioned(
                left: _touchIndicator!.dx - 22,
                top: _touchIndicator!.dy - 22,
                child: IgnorePointer(
                  child: Container(
                    width: 44,
                    height: 44,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: widget.accentColor.withAlpha(72),
                      border: Border.all(
                        color: widget.accentColor,
                        width: 1.5,
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
