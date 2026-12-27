import 'package:flutter/material.dart';

import '../../controllers/remote_controller.dart';
import '../../models/tv_brand.dart';

/// نافذة إدخال كود الاقتران (PIN) الظاهر على شاشات توشيبا وهاير (Android TV / VIDAA)
class PinPairingDialog extends StatefulWidget {
  final RemoteController controller;

  const PinPairingDialog({
    super.key,
    required this.controller,
  });

  @override
  State<PinPairingDialog> createState() => _PinPairingDialogState();
}

class _PinPairingDialogState extends State<PinPairingDialog> {
  final TextEditingController _pinCtrl = TextEditingController();
  bool _submitting = false;

  @override
  void dispose() {
    _pinCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final pin = _pinCtrl.text.trim();
    if (pin.isEmpty) return;

    setState(() => _submitting = true);
    await widget.controller.submitPin(pin);
    if (!mounted) return;
    setState(() => _submitting = false);

    if (widget.controller.isConnected) {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final protocol = widget.controller.activeDevice?.protocol;
    final isAndroidTv = protocol == TvProtocol.androidTvV2;

    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        return AlertDialog(
          backgroundColor: const Color(0xFF161C2B),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(22),
          ),
          title: Row(
            children: [
              const Icon(Icons.password_rounded, color: Color(0xFF00E5FF)),
              const SizedBox(width: 10),
              Text(
                isAndroidTv ? 'كود اقتران Android TV' : 'كود اقتران شاشة VIDAA',
                style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
              ),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                isAndroidTv
                    ? 'اكتب الكود المكون من 6 أرقام/حروف (0-9 و A-F) الظاهر الآن على شاشة التلفزيون:'
                    : 'اكتب الكود المكون من 4 أرقام الظاهر الآن على شاشة التلفزيون:',
                style: const TextStyle(
                  color: Colors.white70,
                  fontSize: 13.5,
                  height: 1.4,
                ),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: _pinCtrl,
                autofocus: true,
                textAlign: TextAlign.center,
                textDirection: TextDirection.ltr,
                keyboardType:
                    isAndroidTv ? TextInputType.text : TextInputType.number,
                maxLength: isAndroidTv ? 6 : 4,
                textCapitalization: TextCapitalization.characters,
                style: const TextStyle(
                  fontSize: 24,
                  letterSpacing: 6,
                  fontWeight: FontWeight.w800,
                  color: Colors.white,
                ),
                decoration: InputDecoration(
                  hintText: isAndroidTv ? 'A1B2C3' : '1234',
                  counterText: '',
                  filled: true,
                  fillColor: const Color(0xFF0F131E),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
                onSubmitted: (_) => _submit(),
              ),
              if (widget.controller.errorMessage != null) ...[
                const SizedBox(height: 10),
                Text(
                  widget.controller.errorMessage!,
                  style: const TextStyle(
                    color: Color(0xFFFF5252),
                    fontSize: 12.5,
                  ),
                ),
              ],
            ],
          ),
          actions: [
            TextButton.icon(
              onPressed: _submitting
                  ? null
                  : () {
                      _pinCtrl.clear();
                      widget.controller.refreshPin();
                    },
              icon: const Icon(Icons.refresh_rounded, size: 17),
              label: const Text('كود جديد'),
            ),
            TextButton(
              onPressed: _submitting ? null : () => Navigator.of(context).pop(),
              child: const Text('إلغاء'),
            ),
            FilledButton(
              onPressed: _submitting ? null : _submit,
              child: _submitting
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Text('تأكيد الاقتران'),
            ),
          ],
        );
      },
    );
  }
}

/// نافذة إرسال نص من كيبورد الموبايل إلى خانة البحث على الشاشة
Future<void> showTvKeyboardDialog(
  BuildContext context,
  RemoteController controller,
) async {
  final textCtrl = TextEditingController();
  await showDialog<void>(
    context: context,
    builder: (ctx) {
      return AlertDialog(
        backgroundColor: const Color(0xFF161C2B),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
        title: const Text(
          'إرسال نص للشاشة',
          style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
        ),
        content: TextField(
          controller: textCtrl,
          autofocus: true,
          decoration: const InputDecoration(
            hintText: 'اكتب للبحث في يوتيوب أو المتصفح...',
            border: OutlineInputBorder(),
          ),
          onSubmitted: (val) {
            controller.sendKeyboardText(val);
            Navigator.of(ctx).pop();
          },
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('إغلاق'),
          ),
          FilledButton.icon(
            onPressed: () {
              controller.sendKeyboardText(textCtrl.text);
              Navigator.of(ctx).pop();
            },
            icon: const Icon(Icons.send_rounded, size: 18),
            label: const Text('إرسال'),
          ),
        ],
      );
    },
  );
}
