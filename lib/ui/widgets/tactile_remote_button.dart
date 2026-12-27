import 'dart:async';
import 'package:flutter/material.dart';

/// زر ريموت تفاعلي بملمس حقيقي يدعم التكرار التلقائي عند الضغط المطول (مثل رفع الصوت والأسهم)
class TactileRemoteButton extends StatefulWidget {
  final Widget child;
  final VoidCallback onPressed;
  final Color? backgroundColor;
  final Color? borderColor;
  final Color? glowColor;
  final double width;
  final double height;
  final BorderRadius? borderRadius;
  final bool isCircle;
  final bool enableHoldRepeat;
  final String? tooltip;

  const TactileRemoteButton({
    super.key,
    required this.child,
    required this.onPressed,
    this.backgroundColor,
    this.borderColor,
    this.glowColor,
    this.width = 58,
    this.height = 52,
    this.borderRadius,
    this.isCircle = false,
    this.enableHoldRepeat = false,
    this.tooltip,
  });

  @override
  State<TactileRemoteButton> createState() => _TactileRemoteButtonState();
}

class _TactileRemoteButtonState extends State<TactileRemoteButton> {
  bool _isPressed = false;
  Timer? _repeatTimer;

  void _handleTapDown(TapDownDetails _) {
    setState(() => _isPressed = true);
    widget.onPressed();
    if (widget.enableHoldRepeat) {
      _repeatTimer?.cancel();
      _repeatTimer = Timer.periodic(const Duration(milliseconds: 170), (_) {
        widget.onPressed();
      });
    }
  }

  void _handleTapEnd() {
    if (_isPressed) {
      setState(() => _isPressed = false);
    }
    _repeatTimer?.cancel();
    _repeatTimer = null;
  }

  @override
  void dispose() {
    _repeatTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final bg = widget.backgroundColor ?? const Color(0xFF181E2C);
    final border = widget.borderColor ?? Colors.white.withAlpha(20);
    final radius = widget.isCircle
        ? BorderRadius.circular(999)
        : (widget.borderRadius ?? BorderRadius.circular(18));

    Widget buttonBody = GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: _handleTapDown,
      onTapUp: (_) => _handleTapEnd(),
      onTapCancel: _handleTapEnd,
      child: AnimatedScale(
        scale: _isPressed ? 0.93 : 1.0,
        duration: const Duration(milliseconds: 80),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 90),
          width: widget.width,
          height: widget.height,
          decoration: BoxDecoration(
            borderRadius: radius,
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: _isPressed
                  ? [
                      bg.withAlpha(217),
                      const Color(0xFF10141E),
                    ]
                  : [
                      Color.lerp(bg, Colors.white, 0.06)!,
                      bg,
                    ],
            ),
            border: Border.all(
              color: _isPressed && widget.glowColor != null
                  ? widget.glowColor!.withAlpha(178)
                  : border,
              width: 1.2,
            ),
            boxShadow: [
              if (widget.glowColor != null)
                BoxShadow(
                  color: widget.glowColor!.withAlpha(_isPressed ? 90 : 36),
                  blurRadius: _isPressed ? 16 : 10,
                  spreadRadius: _isPressed ? 1 : 0,
                ),
              if (!_isPressed)
                BoxShadow(
                  color: Colors.black.withAlpha(115),
                  offset: const Offset(0, 4),
                  blurRadius: 8,
                ),
            ],
          ),
          alignment: Alignment.center,
          child: widget.child,
        ),
      ),
    );

    if (widget.tooltip != null) {
      buttonBody = Tooltip(message: widget.tooltip!, child: buttonBody);
    }
    return buttonBody;
  }
}

/// زر مزدوج رأسي (Rocker) للصوت (+ / -) والقنوات (˄ / ˅)
class VerticalRockerWidget extends StatelessWidget {
  final String label;
  final IconData topIcon;
  final IconData bottomIcon;
  final VoidCallback onTopPressed;
  final VoidCallback onBottomPressed;
  final Color accentColor;
  final bool enableRepeat;

  const VerticalRockerWidget({
    super.key,
    required this.label,
    required this.topIcon,
    required this.bottomIcon,
    required this.onTopPressed,
    required this.onBottomPressed,
    required this.accentColor,
    this.enableRepeat = true,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 68,
      height: 158,
      padding: const EdgeInsets.all(5),
      decoration: BoxDecoration(
        color: const Color(0xFF131824),
        borderRadius: BorderRadius.circular(34),
        border: Border.all(color: Colors.white.withAlpha(20)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withAlpha(115),
            blurRadius: 12,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          TactileRemoteButton(
            width: 56,
            height: 52,
            isCircle: true,
            enableHoldRepeat: enableRepeat,
            glowColor: accentColor,
            backgroundColor: const Color(0xFF1D2436),
            onPressed: onTopPressed,
            child: Icon(topIcon, color: Colors.white, size: 24),
          ),
          Text(
            label,
            style: TextStyle(
              color: Colors.white.withAlpha(166),
              fontSize: 12,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.5,
            ),
          ),
          TactileRemoteButton(
            width: 56,
            height: 52,
            isCircle: true,
            enableHoldRepeat: enableRepeat,
            backgroundColor: const Color(0xFF1D2436),
            onPressed: onBottomPressed,
            child: Icon(bottomIcon, color: Colors.white, size: 24),
          ),
        ],
      ),
    );
  }
}

/// حلقة الأسهم الدائرية (D-Pad) مع زر OK في المنتصف (مع الحفاظ على الاتجاه الفيزيائي لليمين واليسار)
class CircularDPadWidget extends StatelessWidget {
  final VoidCallback onUp;
  final VoidCallback onDown;
  final VoidCallback onLeft;
  final VoidCallback onRight;
  final VoidCallback onOk;
  final Color accentColor;

  const CircularDPadWidget({
    super.key,
    required this.onUp,
    required this.onDown,
    required this.onLeft,
    required this.onRight,
    required this.onOk,
    required this.accentColor,
  });

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: TextDirection.ltr,
      child: Container(
        width: 214,
        height: 214,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          gradient: const RadialGradient(
            colors: [
              Color(0xFF1F273B),
              Color(0xFF131824),
            ],
          ),
          border: Border.all(
            color: accentColor.withAlpha(64),
            width: 1.5,
          ),
          boxShadow: [
            BoxShadow(
              color: accentColor.withAlpha(20),
              blurRadius: 24,
              spreadRadius: 2,
            ),
            BoxShadow(
              color: Colors.black.withAlpha(140),
              blurRadius: 18,
              offset: const Offset(0, 8),
            ),
          ],
        ),
        child: Stack(
          alignment: Alignment.center,
          children: [
            // سهم أعلى
            Positioned(
              top: 10,
              child: TactileRemoteButton(
                width: 62,
                height: 50,
                isCircle: true,
                enableHoldRepeat: true,
                backgroundColor: Colors.transparent,
                borderColor: Colors.transparent,
                onPressed: onUp,
                child: const Icon(
                  Icons.keyboard_arrow_up_rounded,
                  size: 32,
                  color: Colors.white,
                ),
              ),
            ),
            // سهم أسفل
            Positioned(
              bottom: 10,
              child: TactileRemoteButton(
                width: 62,
                height: 50,
                isCircle: true,
                enableHoldRepeat: true,
                backgroundColor: Colors.transparent,
                borderColor: Colors.transparent,
                onPressed: onDown,
                child: const Icon(
                  Icons.keyboard_arrow_down_rounded,
                  size: 32,
                  color: Colors.white,
                ),
              ),
            ),
            // سهم يسار (فيزيائياً على اليسار دائماً)
            Positioned(
              left: 10,
              child: TactileRemoteButton(
                width: 50,
                height: 62,
                isCircle: true,
                enableHoldRepeat: true,
                backgroundColor: Colors.transparent,
                borderColor: Colors.transparent,
                onPressed: onLeft,
                child: const Icon(
                  Icons.keyboard_arrow_left_rounded,
                  size: 32,
                  color: Colors.white,
                ),
              ),
            ),
            // سهم يمين (فيزيائياً على اليمين دائماً)
            Positioned(
              right: 10,
              child: TactileRemoteButton(
                width: 50,
                height: 62,
                isCircle: true,
                enableHoldRepeat: true,
                backgroundColor: Colors.transparent,
                borderColor: Colors.transparent,
                onPressed: onRight,
                child: const Icon(
                  Icons.keyboard_arrow_right_rounded,
                  size: 32,
                  color: Colors.white,
                ),
              ),
            ),
            // زر OK الأوسط
            TactileRemoteButton(
              width: 82,
              height: 82,
              isCircle: true,
              glowColor: accentColor,
              backgroundColor: const Color(0xFF232D44),
              borderColor: accentColor.withAlpha(115),
              onPressed: onOk,
              child: const Text(
                'OK',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 19,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 1.2,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
