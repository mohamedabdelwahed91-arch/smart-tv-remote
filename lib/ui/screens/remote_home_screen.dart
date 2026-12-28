import 'package:flutter/material.dart';

import '../../controllers/remote_controller.dart';
import '../../models/remote_command.dart';
import '../../models/tv_brand.dart';
import '../../models/tv_device.dart';
import '../../protocols/tv_driver.dart';
import '../widgets/device_discovery_sheet.dart';
import '../widgets/pin_pairing_dialog.dart';
import '../widgets/tactile_remote_button.dart';
import '../widgets/touchpad_area.dart';

class RemoteHomeScreen extends StatefulWidget {
  final RemoteController controller;

  const RemoteHomeScreen({
    super.key,
    required this.controller,
  });

  @override
  State<RemoteHomeScreen> createState() => _RemoteHomeScreenState();
}

class _RemoteHomeScreenState extends State<RemoteHomeScreen> {
  int _activeTab = 0; // 0: الريموت, 1: اللمس, 2: الأرقام, 3: التطبيقات
  bool _pinDialogOpen = false;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_handleControllerStateChanges);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_handleControllerStateChanges);
    super.dispose();
  }

  void _handleControllerStateChanges() {
    if (!mounted) return;
    if (widget.controller.connectionState == TvConnectionState.awaitingPin &&
        !_pinDialogOpen) {
      _pinDialogOpen = true;
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => PinPairingDialog(controller: widget.controller),
      ).whenComplete(() {
        _pinDialogOpen = false;
      });
    }
  }

  void _openDiscoverySheet({bool openManual = false}) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => DeviceDiscoverySheet(
        controller: widget.controller,
        initialShowManualForm: openManual,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final device = widget.controller.activeDevice;
        final accent = device?.brand.accentColor ?? const Color(0xFF00E5FF);

        return Scaffold(
          backgroundColor: const Color(0xFF0A0D14),
          body: SafeArea(
            child: Column(
              children: [
                _buildTopBar(accent),
                _buildQuickSavedDevicesBar(accent),
                _buildConnectionStatusBanner(accent),
                _buildModeTabs(accent),
                Expanded(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(18, 10, 18, 20),
                    child: _buildCurrentTabContent(accent),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  // ---------------------------------------------------------------------------
  // الشريط العلوي (اختيار الشاشة + الكيبورد + تغيير البروتوكول + زر الطاقة)
  // ---------------------------------------------------------------------------
  Widget _buildTopBar(Color accent) {
    final device = widget.controller.activeDevice;
    final state = widget.controller.connectionState;

    Color dotColor;
    switch (state) {
      case TvConnectionState.connected:
        dotColor = const Color(0xFF00E676);
        break;
      case TvConnectionState.connecting:
      case TvConnectionState.awaitingPin:
      case TvConnectionState.awaitingTvApproval:
        dotColor = const Color(0xFFFFAB00);
        break;
      case TvConnectionState.error:
        dotColor = const Color(0xFFFF5252);
        break;
      case TvConnectionState.disconnected:
        dotColor = Colors.white38;
        break;
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
      child: Row(
        children: [
          // زر اختيار الشاشة والبحث على الواي فاي
          Expanded(
            child: InkWell(
              borderRadius: BorderRadius.circular(20),
              onTap: () => _openDiscoverySheet(),
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                decoration: BoxDecoration(
                  color: const Color(0xFF141926),
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(color: accent.withAlpha(77)),
                ),
                child: Row(
                  children: [
                    Container(
                      width: 10,
                      height: 10,
                      decoration: BoxDecoration(
                        color: dotColor,
                        shape: BoxShape.circle,
                        boxShadow: [
                          BoxShadow(
                            color: dotColor.withAlpha(153),
                            blurRadius: 6,
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            device?.name ?? 'اضغط لاختيار شاشة على الواي فاي',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 13.5,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          Text(
                            device != null
                                ? '${device.brand.arabicName} • ${device.ip}'
                                : 'سامسونج • توشيبا • هاير',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white54,
                              fontSize: 11.5,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const Icon(
                      Icons.keyboard_arrow_down_rounded,
                      color: Colors.white70,
                    ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          // زر إرسال نص من الكيبورد
          TactileRemoteButton(
            width: 46,
            height: 46,
            isCircle: true,
            tooltip: 'كتابة نص بالكيبورد',
            onPressed: () => showTvKeyboardDialog(context, widget.controller),
            child: const Icon(
              Icons.keyboard_alt_outlined,
              color: Colors.white,
              size: 20,
            ),
          ),
          const SizedBox(width: 8),
          // زر الطاقة (Power + Wake-on-LAN)
          TactileRemoteButton(
            width: 48,
            height: 48,
            isCircle: true,
            tooltip: 'تشغيل / إيقاف الشاشة',
            backgroundColor: const Color(0xFF2B141C),
            borderColor: const Color(0xFFFF4060).withAlpha(140),
            glowColor: const Color(0xFFFF1744),
            onPressed: () => widget.controller.pressKey(RemoteKey.power),
            child: const Icon(
              Icons.power_settings_new_rounded,
              color: Color(0xFFFF5252),
              size: 24,
            ),
          ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // شريط التبديل الفوري بين جميع أجهزتي المسجلة دائماً (أكثر من سامسونج + توشيبا + هاير)
  // ---------------------------------------------------------------------------
  Widget _buildQuickSavedDevicesBar(Color accent) {
    final saved = widget.controller.savedDevices;

    return SizedBox(
      height: 40,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 3),
        children: [
          for (final dev in saved) ...[
            _buildSavedDeviceChip(dev),
            const SizedBox(width: 7),
          ],
          ActionChip(
            backgroundColor: const Color(0xFF121826),
            side: BorderSide(
              color: const Color(0xFF00E5FF).withAlpha(102),
            ),
            avatar: const Icon(
              Icons.add_rounded,
              size: 16,
              color: Color(0xFF00E5FF),
            ),
            label: const Text(
              'تسجيل جهاز',
              style: TextStyle(
                color: Color(0xFF00E5FF),
                fontSize: 11.5,
                fontWeight: FontWeight.w700,
              ),
            ),
            onPressed: () => _openDiscoverySheet(openManual: true),
          ),
        ],
      ),
    );
  }

  Widget _buildSavedDeviceChip(TvDevice dev) {
    final isActive = widget.controller.activeDevice?.id == dev.id;
    final st = widget.controller.stateForDevice(dev.id);
    final brandColor = dev.brand.accentColor;

    Color dotColor = Colors.white30;
    if (st == TvConnectionState.connected) {
      dotColor = const Color(0xFF00E676);
    } else if (st == TvConnectionState.connecting ||
        st == TvConnectionState.awaitingPin ||
        st == TvConnectionState.awaitingTvApproval) {
      dotColor = const Color(0xFFFFAB00);
    }

    return GestureDetector(
      onTap: () => widget.controller.connectToDevice(dev),
      onLongPress: () => showEditTvDialog(context, widget.controller, dev),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: isActive ? brandColor.withAlpha(51) : const Color(0xFF121826),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(
            color: isActive ? brandColor : Colors.white12,
            width: isActive ? 1.3 : 1.0,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 18,
              height: 18,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: brandColor.withAlpha(51),
                shape: BoxShape.circle,
              ),
              child: Text(
                dev.brand.englishName.substring(0, 1),
                style: TextStyle(
                  color: brandColor,
                  fontSize: 10,
                  fontWeight: FontWeight.w900,
                ),
              ),
            ),
            const SizedBox(width: 5),
            Container(
              width: 7,
              height: 7,
              decoration: BoxDecoration(
                color: dotColor,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 5),
            Text(
              dev.name,
              style: TextStyle(
                color: isActive ? Colors.white : Colors.white70,
                fontSize: 12,
                fontWeight: isActive ? FontWeight.w800 : FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // شريط حالة الاقتران أو التنبيهات (موافقة سامسونج / كود PIN / تبديل النظام)
  // ---------------------------------------------------------------------------
  Widget _buildConnectionStatusBanner(Color accent) {
    final state = widget.controller.connectionState;
    final error = widget.controller.errorMessage;
    final device = widget.controller.activeDevice;

    if (state == TvConnectionState.awaitingTvApproval) {
      return _statusCard(
        color: const Color(0xFF2979FF),
        icon: Icons.tv_rounded,
        message:
            'انظر إلى شاشة سامسونج الآن واضغط "سماح / Allow" بالريموت الأصلي (مطلوب أول مرة فقط).',
      );
    }

    if (state == TvConnectionState.awaitingPin) {
      return _statusCard(
        color: const Color(0xFFFFAB00),
        icon: Icons.pin_rounded,
        message: 'الشاشة تعرض كود PIN للاقتران.',
        actionLabel: 'إدخال الكود',
        onAction: () {
          showDialog<void>(
            context: context,
            builder: (_) => PinPairingDialog(controller: widget.controller),
          );
        },
      );
    }

    if (state == TvConnectionState.error && error != null) {
      return _statusCard(
        color: const Color(0xFFFF5252),
        icon: Icons.error_outline_rounded,
        message: error,
        actionLabel: 'إعادة المحاولة',
        onAction: widget.controller.reconnect,
        secondaryAction: device != null ? _showProtocolPickerDialog : null,
        secondaryLabel: device != null ? 'تغيير النظام' : null,
      );
    }

    return const SizedBox.shrink();
  }

  Widget _statusCard({
    required Color color,
    required IconData icon,
    required String message,
    String? actionLabel,
    VoidCallback? onAction,
    String? secondaryLabel,
    VoidCallback? secondaryAction,
  }) {
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 4, 16, 6),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: color.withAlpha(36),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: color.withAlpha(115)),
      ),
      child: Row(
        children: [
          Icon(icon, color: color, size: 20),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              message,
              style: const TextStyle(color: Colors.white, fontSize: 12),
            ),
          ),
          if (secondaryLabel != null && secondaryAction != null)
            TextButton(
              onPressed: secondaryAction,
              child: Text(secondaryLabel, style: const TextStyle(fontSize: 12)),
            ),
          if (actionLabel != null && onAction != null)
            TextButton(
              onPressed: onAction,
              child: Text(actionLabel, style: const TextStyle(fontSize: 12)),
            ),
        ],
      ),
    );
  }

  void _showProtocolPickerDialog() {
    final device = widget.controller.activeDevice;
    if (device == null) return;

    showDialog<void>(
      context: context,
      builder: (ctx) {
        return SimpleDialog(
          backgroundColor: const Color(0xFF161C2B),
          title: Text('اختر نظام شاشة ${device.brand.arabicName}'),
          children: TvProtocol.values.map((protocol) {
            final isCurrent = device.protocol == protocol;
            return SimpleDialogOption(
              onPressed: () {
                Navigator.of(ctx).pop();
                widget.controller.switchDeviceProtocol(protocol);
              },
              child: Row(
                children: [
                  Icon(
                    isCurrent
                        ? Icons.radio_button_checked_rounded
                        : Icons.radio_button_off_rounded,
                    color: isCurrent ? const Color(0xFF00E5FF) : Colors.white38,
                    size: 20,
                  ),
                  const SizedBox(width: 10),
                  Expanded(child: Text(protocol.arabicLabel)),
                ],
              ),
            );
          }).toList(),
        );
      },
    );
  }

  // ---------------------------------------------------------------------------
  // شريط التبويبات (الريموت / لوحة اللمس / الأرقام والألوان / التطبيقات)
  // ---------------------------------------------------------------------------
  Widget _buildModeTabs(Color accent) {
    final tabs = [
      (Icons.settings_remote_rounded, 'الريموت'),
      (Icons.touch_app_rounded, 'اللمس'),
      (Icons.dialpad_rounded, 'الأرقام'),
      (Icons.apps_rounded, 'التطبيقات'),
    ];

    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: const Color(0xFF131824),
        borderRadius: BorderRadius.circular(18),
      ),
      child: Row(
        children: List.generate(tabs.length, (idx) {
          final selected = _activeTab == idx;
          return Expanded(
            child: GestureDetector(
              onTap: () => setState(() => _activeTab = idx),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 180),
                padding: const EdgeInsets.symmetric(vertical: 9),
                decoration: BoxDecoration(
                  color: selected
                      ? accent.withAlpha(51)
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(14),
                  border: selected
                      ? Border.all(color: accent.withAlpha(115))
                      : null,
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(
                      tabs[idx].$1,
                      size: 16,
                      color: selected ? accent : Colors.white60,
                    ),
                    const SizedBox(width: 5),
                    Text(
                      tabs[idx].$2,
                      style: TextStyle(
                        color: selected ? Colors.white : Colors.white60,
                        fontSize: 12.5,
                        fontWeight:
                            selected ? FontWeight.w700 : FontWeight.w500,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        }),
      ),
    );
  }

  Widget _buildCurrentTabContent(Color accent) {
    switch (_activeTab) {
      case 0:
        return _buildMainRemoteTab(accent);
      case 1:
        return _buildTouchpadTab(accent);
      case 2:
        return _buildNumpadAndColorsTab(accent);
      case 3:
        return _buildAppsAndSettingsTab(accent);
      default:
        return _buildMainRemoteTab(accent);
    }
  }

  // ---------------------------------------------------------------------------
  // تبويب 1: الريموت الرئيسي الكامل
  // ---------------------------------------------------------------------------
  Widget _buildMainRemoteTab(Color accent) {
    final c = widget.controller;
    return Column(
      children: [
        // صف المدخلات والإعدادات العلوي
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            _labeledSmallButton(
              label: 'المصدر',
              icon: Icons.input_rounded,
              onTap: () => c.pressKey(RemoteKey.source),
            ),
            _labeledSmallButton(
              label: 'القائمة',
              icon: Icons.tune_rounded,
              onTap: () => c.pressKey(RemoteKey.menu),
            ),
            _labeledSmallButton(
              label: 'معلومات',
              icon: Icons.info_outline_rounded,
              onTap: () => c.pressKey(RemoteKey.info),
            ),
            _labeledSmallButton(
              label: 'الدليل',
              icon: Icons.live_tv_rounded,
              onTap: () => c.pressKey(RemoteKey.guide),
            ),
          ],
        ),
        const SizedBox(height: 18),

        // حلقة الأسهم الدائرية (D-Pad)
        CircularDPadWidget(
          accentColor: accent,
          onUp: () => c.pressKey(RemoteKey.up),
          onDown: () => c.pressKey(RemoteKey.down),
          onLeft: () => c.pressKey(RemoteKey.left),
          onRight: () => c.pressKey(RemoteKey.right),
          onOk: () => c.pressKey(RemoteKey.ok),
        ),
        const SizedBox(height: 16),

        // صف الرجوع والرئيسية والخروج
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
          children: [
            _labeledSmallButton(
              label: 'رجوع',
              icon: Icons.undo_rounded,
              width: 84,
              onTap: () => c.pressKey(RemoteKey.back),
            ),
            TactileRemoteButton(
              width: 68,
              height: 54,
              glowColor: accent,
              backgroundColor: const Color(0xFF1E263A),
              onPressed: () => c.pressKey(RemoteKey.home),
              child: const Icon(
                Icons.home_rounded,
                color: Colors.white,
                size: 26,
              ),
            ),
            _labeledSmallButton(
              label: 'خروج',
              icon: Icons.close_rounded,
              width: 84,
              onTap: () => c.pressKey(RemoteKey.exit),
            ),
          ],
        ),
        const SizedBox(height: 20),

        // أزرار الصوت (يمين/يسار) وكتم الصوت والقنوات
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
          children: [
            VerticalRockerWidget(
              label: 'الصوت',
              topIcon: Icons.add_rounded,
              bottomIcon: Icons.remove_rounded,
              accentColor: accent,
              onTopPressed: () => c.pressKey(RemoteKey.volUp),
              onBottomPressed: () => c.pressKey(RemoteKey.volDown),
            ),
            Column(
              children: [
                TactileRemoteButton(
                  width: 62,
                  height: 56,
                  isCircle: true,
                  tooltip: 'كتم الصوت',
                  onPressed: () => c.pressKey(RemoteKey.mute),
                  child: const Icon(
                    Icons.volume_off_rounded,
                    color: Color(0xFFFF8A80),
                    size: 24,
                  ),
                ),
                  const SizedBox(height: 12),
                  _labeledSmallButton(
                    label: 'القنوات',
                    icon: Icons.format_list_numbered_rtl_rounded,
                    width: 72,
                    height: 46,
                    onTap: () => c.pressKey(RemoteKey.chList),
                  ),
                  const SizedBox(height: 10),
                  _labeledSmallButton(
                    label: 'ترجمة',
                    icon: Icons.subtitles_outlined,
                    width: 72,
                    height: 46,
                    onTap: () => c.pressKey(RemoteKey.subtitle),
                  ),
              ],
            ),
            VerticalRockerWidget(
              label: 'القناة',
              topIcon: Icons.keyboard_arrow_up_rounded,
              bottomIcon: Icons.keyboard_arrow_down_rounded,
              accentColor: accent,
              enableRepeat: false,
              onTopPressed: () => c.pressKey(RemoteKey.chUp),
              onBottomPressed: () => c.pressKey(RemoteKey.chDown),
            ),
          ],
        ),
        const SizedBox(height: 20),

        // شريط التحكم في الفيديو والميديا (باتجاه فيزيائي قياسي LTR)
        Directionality(
          textDirection: TextDirection.ltr,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              TactileRemoteButton(
                width: 58,
                height: 46,
                onPressed: () => c.pressKey(RemoteKey.rewind),
                child: const Icon(Icons.fast_rewind_rounded, color: Colors.white),
              ),
              TactileRemoteButton(
                width: 64,
                height: 46,
                glowColor: accent,
                onPressed: () => c.pressKey(RemoteKey.play),
                child: const Icon(Icons.play_arrow_rounded, color: Colors.white),
              ),
              TactileRemoteButton(
                width: 64,
                height: 46,
                onPressed: () => c.pressKey(RemoteKey.pause),
                child: const Icon(Icons.pause_rounded, color: Colors.white),
              ),
              TactileRemoteButton(
                width: 58,
                height: 46,
                onPressed: () => c.pressKey(RemoteKey.stop),
                child: const Icon(Icons.stop_rounded, color: Colors.white),
              ),
              TactileRemoteButton(
                width: 58,
                height: 46,
                onPressed: () => c.pressKey(RemoteKey.fastForward),
                child:
                    const Icon(Icons.fast_forward_rounded, color: Colors.white),
              ),
            ],
          ),
        ),
      ],
    );
  }

  // ---------------------------------------------------------------------------
  // تبويب 2: لوحة اللمس (Touchpad)
  // ---------------------------------------------------------------------------
  Widget _buildTouchpadTab(Color accent) {
    final c = widget.controller;
    return Column(
      children: [
        TouchpadArea(
          accentColor: accent,
          onKeyTriggered: c.pressKey,
        ),
        const SizedBox(height: 18),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
          children: [
            _labeledSmallButton(
              label: 'رجوع',
              icon: Icons.undo_rounded,
              width: 92,
              onTap: () => c.pressKey(RemoteKey.back),
            ),
            _labeledSmallButton(
              label: 'الرئيسية',
              icon: Icons.home_rounded,
              width: 96,
              onTap: () => c.pressKey(RemoteKey.home),
            ),
            _labeledSmallButton(
              label: 'كتم',
              icon: Icons.volume_off_rounded,
              width: 92,
              onTap: () => c.pressKey(RemoteKey.mute),
            ),
          ],
        ),
        const SizedBox(height: 20),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
          children: [
            VerticalRockerWidget(
              label: 'الصوت',
              topIcon: Icons.add_rounded,
              bottomIcon: Icons.remove_rounded,
              accentColor: accent,
              onTopPressed: () => c.pressKey(RemoteKey.volUp),
              onBottomPressed: () => c.pressKey(RemoteKey.volDown),
            ),
            VerticalRockerWidget(
              label: 'القناة',
              topIcon: Icons.keyboard_arrow_up_rounded,
              bottomIcon: Icons.keyboard_arrow_down_rounded,
              accentColor: accent,
              enableRepeat: false,
              onTopPressed: () => c.pressKey(RemoteKey.chUp),
              onBottomPressed: () => c.pressKey(RemoteKey.chDown),
            ),
          ],
        ),
      ],
    );
  }

  // ---------------------------------------------------------------------------
  // تبويب 3: الأرقام وأزرار الألوان للريسيفر الداخلي
  // ---------------------------------------------------------------------------
  Widget _buildNumpadAndColorsTab(Color accent) {
    final c = widget.controller;
    final rows = [
      [
        ('1', RemoteKey.num1),
        ('2', RemoteKey.num2),
        ('3', RemoteKey.num3),
      ],
      [
        ('4', RemoteKey.num4),
        ('5', RemoteKey.num5),
        ('6', RemoteKey.num6),
      ],
      [
        ('7', RemoteKey.num7),
        ('8', RemoteKey.num8),
        ('9', RemoteKey.num9),
      ],
    ];

    return Column(
      children: [
        // أزرار الألوان الأربعة (أحمر / أخضر / أصفر / أزرق)
        Directionality(
          textDirection: TextDirection.ltr,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
            children: [
              _colorDotButton(
                const Color(0xFFFF1744),
                () => c.pressKey(RemoteKey.red),
              ),
              _colorDotButton(
                const Color(0xFF00E676),
                () => c.pressKey(RemoteKey.green),
              ),
              _colorDotButton(
                const Color(0xFFFFEA00),
                () => c.pressKey(RemoteKey.yellow),
              ),
              _colorDotButton(
                const Color(0xFF2979FF),
                () => c.pressKey(RemoteKey.blue),
              ),
            ],
          ),
        ),
        const SizedBox(height: 20),

        // لوحة الأرقام القياسية (1-2-3 من اليسار لليمين كما في الريموت الحقيقي)
        Directionality(
          textDirection: TextDirection.ltr,
          child: Column(
            children: [
              for (final row in rows) ...[
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: row.map((item) {
                    return TactileRemoteButton(
                      width: 92,
                      height: 60,
                      onPressed: () => c.pressKey(item.$2),
                      child: Text(
                        item.$1,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 22,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    );
                  }).toList(),
                ),
                const SizedBox(height: 12),
              ],
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [
                  _labeledSmallButton(
                    label: 'القنوات',
                    icon: Icons.list_alt_rounded,
                    width: 92,
                    height: 60,
                    onTap: () => c.pressKey(RemoteKey.chList),
                  ),
                  TactileRemoteButton(
                    width: 92,
                    height: 60,
                    onPressed: () => c.pressKey(RemoteKey.num0),
                    child: const Text(
                      '0',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 22,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  _labeledSmallButton(
                    label: 'رجوع',
                    icon: Icons.undo_rounded,
                    width: 92,
                    height: 60,
                    onTap: () => c.pressKey(RemoteKey.back),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  // ---------------------------------------------------------------------------
  // تبويب 4: اختصارات التطبيقات وإعدادات النظام
  // ---------------------------------------------------------------------------
  Widget _buildAppsAndSettingsTab(Color accent) {
    final c = widget.controller;
    final appCards = [
      (TvAppShortcut.youtube, const Color(0xFFFF1744), Icons.play_circle_fill_rounded),
      (TvAppShortcut.netflix, const Color(0xFFD50000), Icons.movie_filter_rounded),
      (TvAppShortcut.shahid, const Color(0xFF00E676), Icons.live_tv_rounded),
      (TvAppShortcut.watchit, const Color(0xFFFF9100), Icons.smart_display_rounded),
      (TvAppShortcut.osnplus, const Color(0xFFE040FB), Icons.hd_rounded),
      (TvAppShortcut.yangoplay, const Color(0xFFFF3D00), Icons.play_arrow_rounded),
      (TvAppShortcut.primeVideo, const Color(0xFF00B0FF), Icons.ondemand_video_rounded),
      (TvAppShortcut.browser, const Color(0xFFAB47BC), Icons.public_rounded),
    ];

    final currentVol = (c.currentVolume ?? 15).clamp(0, 100);
    final sources = [
      ('tv', 'TV'),
      ('hdmi1', 'HDMI 1'),
      ('hdmi2', 'HDMI 2'),
      ('hdmi3', 'HDMI 3'),
      ('av', 'AV'),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text(
          'تحكم مباشر بمستوى الصوت (0–100)',
          style: TextStyle(
            color: Colors.white70,
            fontSize: 13.5,
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: 8),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          decoration: BoxDecoration(
            color: const Color(0xFF141A28),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: Colors.white10),
          ),
          child: Row(
            children: [
              const Icon(Icons.volume_up_rounded, color: Colors.white70, size: 20),
              Expanded(
                child: Slider(
                  value: currentVol.toDouble(),
                  min: 0,
                  max: 100,
                  activeColor: accent,
                  onChanged: (val) => c.setVolumeLevel(val.round()),
                ),
              ),
              SizedBox(
                width: 30,
                child: Text(
                  '$currentVol',
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        const Text(
          'اختيار مدخل الشاشة المباشر (HDMI / TV)',
          style: TextStyle(
            color: Colors.white70,
            fontSize: 13.5,
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: 8),
        Directionality(
          textDirection: TextDirection.ltr,
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: sources
                  .map(
                    (s) => Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: TactileRemoteButton(
                        width: 72,
                        height: 42,
                        onPressed: () => c.changeInputSource(s.$1),
                        child: Text(
                          s.$2,
                          style: const TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.w700,
                            fontSize: 12.5,
                          ),
                        ),
                      ),
                    ),
                  )
                  .toList(),
            ),
          ),
        ),
        const SizedBox(height: 18),
        const Text(
          'تشغيل سريع للتطبيقات على الشاشة',
          style: TextStyle(
            color: Colors.white70,
            fontSize: 13.5,
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 12,
          runSpacing: 12,
          children: appCards.map((item) {
            final width = (MediaQuery.of(context).size.width - 48) / 2;
            return TactileRemoteButton(
              width: width,
              height: 68,
              glowColor: item.$2,
              borderColor: item.$2.withAlpha(102),
              onPressed: () => c.launchTvApp(item.$1),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(item.$3, color: item.$2, size: 26),
                  const SizedBox(width: 8),
                  Text(
                    item.$1.label,
                    style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w700,
                      fontSize: 14,
                    ),
                  ),
                ],
              ),
            );
          }).toList(),
        ),
        const SizedBox(height: 22),
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: const Color(0xFF141A28),
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: Colors.white10),
          ),
          child: Column(
            children: [
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text(
                  'الاهتزاز عند ضغط الأزرار',
                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                ),
                value: c.hapticEnabled,
                onChanged: (_) => c.toggleHaptic(),
              ),
              if (c.activeDevice != null) ...[
                const Divider(color: Colors.white10),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.edit_note_rounded),
                  title: const Text(
                    'بيانات وتسمية الشاشة الحالية',
                    style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                  ),
                  subtitle: Text(
                    '${c.activeDevice!.name} (${c.activeDevice!.brand.arabicName} • ${c.activeDevice!.ip})',
                    style: const TextStyle(fontSize: 12, color: Colors.white60),
                  ),
                  trailing: TextButton(
                    onPressed: () => showEditTvDialog(
                      context,
                      c,
                      c.activeDevice!,
                    ),
                    child: const Text('تعديل'),
                  ),
                ),
                const Divider(color: Colors.white10),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.settings_ethernet_rounded),
                  title: const Text(
                    'بروتوكول الاتصال الحالي',
                    style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                  ),
                  subtitle: Text(
                    c.activeDevice!.protocol.arabicLabel,
                    style: const TextStyle(fontSize: 12, color: Colors.white60),
                  ),
                  trailing: TextButton(
                    onPressed: _showProtocolPickerDialog,
                    child: const Text('تغيير'),
                  ),
                ),
              ],
              const Divider(color: Colors.white10),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  onPressed: () => _openDiscoverySheet(),
                  icon: const Icon(Icons.devices_rounded, size: 18),
                  label: const Text('إدارة أجهزتي المسجلة أو تسجيل شاشة جديدة'),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _labeledSmallButton({
    required String label,
    required IconData icon,
    required VoidCallback onTap,
    double width = 72,
    double height = 52,
  }) {
    return TactileRemoteButton(
      width: width,
      height: height,
      onPressed: onTap,
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(icon, color: Colors.white, size: 19),
          const SizedBox(height: 3),
          Text(
            label,
            style: const TextStyle(
              color: Colors.white70,
              fontSize: 11,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }

  Widget _colorDotButton(Color color, VoidCallback onTap) {
    return TactileRemoteButton(
      width: 66,
      height: 38,
      glowColor: color,
      borderColor: color.withAlpha(153),
      onPressed: onTap,
      child: Container(
        width: 24,
        height: 10,
        decoration: BoxDecoration(
          color: color,
          borderRadius: BorderRadius.circular(8),
        ),
      ),
    );
  }
}
