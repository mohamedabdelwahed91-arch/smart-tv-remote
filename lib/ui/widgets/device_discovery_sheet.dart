import 'package:flutter/material.dart';

import '../../controllers/remote_controller.dart';
import '../../models/tv_brand.dart';
import '../../models/tv_device.dart';
import '../../protocols/tv_driver.dart';

/// نافذة موحدة لتسمية الشاشة باسم مخصص دائم مع اختصارات جاهزة للغرف
Future<void> showRenameTvDialog(
  BuildContext context,
  RemoteController controller,
  TvDevice device,
) async {
  final textCtrl = TextEditingController(text: device.name);
  const presets = [
    'شاشة الصالة',
    'شاشة غرفة النوم',
    'شاشة الليفينج',
    'شاشة الأطفال',
    'شاشة المكتب',
  ];

  await showDialog<void>(
    context: context,
    builder: (ctx) {
      return AlertDialog(
        backgroundColor: const Color(0xFF151B2A),
        title: const Text('✏️ تسمية الشاشة'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              'اختر اسماً سريعاً أو اكتب الاسم الذي تريده (سيُحفظ بشكل دائم):',
              style: TextStyle(color: Colors.white60, fontSize: 12.5),
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: presets
                  .map(
                    (p) => ActionChip(
                      label: Text(p, style: const TextStyle(fontSize: 12)),
                      onPressed: () {
                        textCtrl.text = p;
                        textCtrl.selection = TextSelection.fromPosition(
                          TextPosition(offset: p.length),
                        );
                      },
                    ),
                  )
                  .toList(),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: textCtrl,
              autofocus: true,
              maxLength: 40,
              decoration: const InputDecoration(
                hintText: 'اكتب اسم الشاشة هنا...',
                border: OutlineInputBorder(),
              ),
              onSubmitted: (val) {
                if (val.trim().isNotEmpty) {
                  controller.renameDevice(device.id, val);
                  Navigator.of(ctx).pop();
                }
              },
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('إلغاء'),
          ),
          FilledButton(
            onPressed: () {
              if (textCtrl.text.trim().isNotEmpty) {
                controller.renameDevice(device.id, textCtrl.text);
                Navigator.of(ctx).pop();
              }
            },
            child: const Text('حفظ الاسم'),
          ),
        ],
      );
    },
  );
  textCtrl.dispose();
}

/// نافذة البحث التلقائي عن الشاشات على الواي فاي وإضافة الشاشات يدوياً بالـ IP
class DeviceDiscoverySheet extends StatefulWidget {
  final RemoteController controller;

  const DeviceDiscoverySheet({
    super.key,
    required this.controller,
  });

  @override
  State<DeviceDiscoverySheet> createState() => _DeviceDiscoverySheetState();
}

class _DeviceDiscoverySheetState extends State<DeviceDiscoverySheet> {
  TvBrand? _brandFilter;
  bool _showManualForm = false;

  final TextEditingController _ipCtrl = TextEditingController();
  final TextEditingController _nameCtrl = TextEditingController();
  final TextEditingController _macCtrl = TextEditingController();
  TvBrand _selectedBrand = TvBrand.samsung;
  TvProtocol? _selectedProtocol; // null = اكتشاف تلقائي
  bool _isAddingManual = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      widget.controller.startDiscovery();
    });
  }

  @override
  void dispose() {
    widget.controller.stopDiscovery();
    _ipCtrl.dispose();
    _nameCtrl.dispose();
    _macCtrl.dispose();
    super.dispose();
  }

  Future<void> _submitManualDevice() async {
    final ip = _ipCtrl.text.trim();
    if (!RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(ip)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('أدخل عنوان IP صحيح للشاشة (مثال: 192.168.1.50)'),
        ),
      );
      return;
    }

    setState(() => _isAddingManual = true);
    try {
      await widget.controller.addManualDevice(
        ip: ip,
        brand: _selectedBrand,
        customName: _nameCtrl.text,
        protocol: _selectedProtocol,
        macAddress: _macCtrl.text,
      );
      if (mounted) Navigator.of(context).pop();
    } finally {
      if (mounted) setState(() => _isAddingManual = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final saved = widget.controller.savedDevices;
        final discovered = widget.controller.discoveredDevices.where((d) {
          if (_brandFilter == null) return true;
          return d.brand == _brandFilter;
        }).toList();

        return DraggableScrollableSheet(
          initialChildSize: 0.82,
          minChildSize: 0.55,
          maxChildSize: 0.94,
          expand: false,
          builder: (context, scrollController) {
            return Container(
              decoration: const BoxDecoration(
                color: Color(0xFF101520),
                borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
              ),
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
              child: ListView(
                controller: scrollController,
                children: [
                  Center(
                    child: Container(
                      width: 44,
                      height: 4,
                      decoration: BoxDecoration(
                        color: Colors.white24,
                        borderRadius: BorderRadius.circular(4),
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      const Icon(Icons.tv_rounded, color: Color(0xFF00E5FF)),
                      const SizedBox(width: 10),
                      const Expanded(
                        child: Text(
                          'الاتصال بشاشة على الواي فاي',
                          style: TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w800,
                            color: Colors.white,
                          ),
                        ),
                      ),
                      TextButton.icon(
                        onPressed: () {
                          setState(() => _showManualForm = !_showManualForm);
                        },
                        icon: Icon(
                          _showManualForm
                              ? Icons.radar_rounded
                              : Icons.add_link_rounded,
                          size: 18,
                        ),
                        label: Text(
                          _showManualForm ? 'البحث التلقائي' : 'إضافة بـ IP',
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  if (_showManualForm)
                    _buildManualAddCard()
                  else ...[
                    _buildBrandFilterChips(),
                    const SizedBox(height: 16),
                    if (saved.isNotEmpty) ...[
                      const Text(
                        'الشاشات المحفوظة',
                        style: TextStyle(
                          color: Colors.white70,
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 8),
                      ...saved.map(
                        (device) => _buildDeviceTile(
                          device,
                          isSaved: true,
                        ),
                      ),
                      const SizedBox(height: 16),
                    ],
                    Row(
                      children: [
                        const Text(
                          'الشاشات المكتشفة على الشبكة',
                          style: TextStyle(
                            color: Colors.white70,
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const Spacer(),
                        if (widget.controller.isScanning)
                          const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        else
                          IconButton(
                            onPressed: widget.controller.startDiscovery,
                            icon: const Icon(Icons.refresh_rounded, size: 20),
                            tooltip: 'إعادة البحث',
                          ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    if (discovered.isEmpty)
                      Container(
                        padding: const EdgeInsets.all(20),
                        decoration: BoxDecoration(
                          color: const Color(0xFF171D2B),
                          borderRadius: BorderRadius.circular(18),
                          border: Border.all(color: Colors.white10),
                        ),
                        child: Column(
                          children: [
                            Icon(
                              widget.controller.isScanning
                                  ? Icons.wifi_find_rounded
                                  : Icons.tv_off_rounded,
                              size: 40,
                              color: Colors.white54,
                            ),
                            const SizedBox(height: 12),
                            Text(
                              widget.controller.isScanning
                                  ? 'جاري البحث عن شاشات سامسونج وتوشيبا وهاير على نفس الراوتر...'
                                  : 'لم تظهر شاشات تلقائياً؟ تأكد أن الشاشة مفتوحة وعلى نفس شبكة الـ Wi-Fi، أو أضفها مباشرة بعنوان الـ IP.',
                              textAlign: TextAlign.center,
                              style: const TextStyle(
                                color: Colors.white70,
                                fontSize: 13,
                                height: 1.5,
                              ),
                            ),
                            const SizedBox(height: 12),
                            OutlinedButton.icon(
                              onPressed: () {
                                setState(() => _showManualForm = true);
                              },
                              icon: const Icon(Icons.edit_rounded, size: 18),
                              label: const Text('إدخال عنوان IP الشاشة يدوياً'),
                            ),
                          ],
                        ),
                      )
                    else
                      ...discovered.map(_buildDeviceTile),
                  ],
                ],
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildBrandFilterChips() {
    final items = <(String, TvBrand?)>[
      ('الكل', null),
      ('سامسونج', TvBrand.samsung),
      ('توشيبا', TvBrand.toshiba),
      ('هاير', TvBrand.haier),
    ];

    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: items.map((item) {
          final isSelected = _brandFilter == item.$2;
          return Padding(
            padding: const EdgeInsets.only(left: 8),
            child: ChoiceChip(
              label: Text(item.$1),
              selected: isSelected,
              onSelected: (_) => setState(() => _brandFilter = item.$2),
              selectedColor:
                  (item.$2?.accentColor ?? const Color(0xFF00E5FF))
                      .withAlpha(64),
            ),
          );
        }).toList(),
      ),
    );
  }

  Widget _buildDeviceTile(TvDevice device, {bool isSaved = false}) {
    final isActive = widget.controller.activeDevice?.id == device.id;
    final st = widget.controller.stateForDevice(device.id);
    final isOnline = st == TvConnectionState.connected;

    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      decoration: BoxDecoration(
        color: isActive ? const Color(0xFF1E2942) : const Color(0xFF161C2A),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: isActive
              ? device.brand.accentColor.withAlpha(178)
              : Colors.white10,
        ),
      ),
      child: ListTile(
        onTap: () {
          widget.controller.connectToDevice(device);
          Navigator.of(context).pop();
        },
        leading: CircleAvatar(
          backgroundColor: device.brand.accentColor.withAlpha(46),
          child: Text(
            device.brand.englishName.substring(0, 1),
            style: TextStyle(
              color: device.brand.accentColor,
              fontWeight: FontWeight.w800,
            ),
          ),
        ),
        title: Row(
          children: [
            Flexible(
              child: Text(
                device.name,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: Colors.white,
                  fontWeight: FontWeight.w700,
                  fontSize: 14.5,
                ),
              ),
            ),
            if (isOnline || device.isPaired) ...[
              const SizedBox(width: 6),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(
                  color: isOnline
                      ? const Color(0xFF00E676).withAlpha(46)
                      : Colors.white10,
                  borderRadius: BorderRadius.circular(99),
                ),
                child: Text(
                  isOnline ? 'متصل دائماً' : 'وضع استعداد',
                  style: TextStyle(
                    color: isOnline
                        ? const Color(0xFF00E676)
                        : Colors.white54,
                    fontSize: 10.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ],
        ),
        subtitle: Text(
          '${device.brand.arabicName} • ${device.ip} • ${device.protocol.arabicLabel}',
          style: const TextStyle(color: Colors.white60, fontSize: 12),
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton(
              icon: const Icon(
                Icons.edit_outlined,
                color: Colors.white60,
                size: 19,
              ),
              tooltip: 'تسمية الشاشة',
              onPressed: () =>
                  showRenameTvDialog(context, widget.controller, device),
            ),
            if (isSaved)
              IconButton(
                icon: const Icon(
                  Icons.delete_outline_rounded,
                  color: Colors.white38,
                  size: 20,
                ),
                tooltip: 'حذف',
                onPressed: () =>
                    widget.controller.removeSavedDevice(device.id),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildManualAddCard() {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: const Color(0xFF171D2C),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: Colors.white12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text(
            'إضافة شاشة يدوياً عبر عنوان الـ IP',
            style: TextStyle(
              color: Colors.white,
              fontWeight: FontWeight.w700,
              fontSize: 15,
            ),
          ),
          const SizedBox(height: 6),
          const Text(
            'يمكنك معرفة عنوان الـ IP من إعدادات الشاشة > الشبكة > حالة الشبكة.',
            style: TextStyle(color: Colors.white60, fontSize: 12),
          ),
          const SizedBox(height: 14),
          DropdownButtonFormField<TvBrand>(
            value: _selectedBrand,
            decoration: const InputDecoration(
              labelText: 'ماركة الشاشة',
              border: OutlineInputBorder(),
            ),
            items: [
              TvBrand.samsung,
              TvBrand.toshiba,
              TvBrand.haier,
              TvBrand.generic,
            ]
                .map(
                  (b) => DropdownMenuItem(
                    value: b,
                    child: Text('${b.arabicName} (${b.englishName})'),
                  ),
                )
                .toList(),
            onChanged: (val) {
              if (val != null) {
                setState(() {
                  _selectedBrand = val;
                  _selectedProtocol = null;
                });
              }
            },
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _ipCtrl,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            textDirection: TextDirection.ltr,
            decoration: const InputDecoration(
              labelText: 'عنوان IP الشاشة (مطلوب)',
              hintText: '192.168.1.50',
              border: OutlineInputBorder(),
              prefixIcon: Icon(Icons.router_rounded),
            ),
          ),
          const SizedBox(height: 12),
          DropdownButtonFormField<TvProtocol?>(
            value: _selectedProtocol,
            isExpanded: true,
            decoration: const InputDecoration(
              labelText: 'نظام تشغيل الشاشة',
              border: OutlineInputBorder(),
            ),
            items: [
              const DropdownMenuItem<TvProtocol?>(
                value: null,
                child: Text('اكتشاف تلقائي ذكي للنظام (موصى به)'),
              ),
              ..._selectedBrand.supportedProtocols.map(
                (p) => DropdownMenuItem<TvProtocol?>(
                  value: p,
                  child: Text(p.arabicLabel),
                ),
              ),
            ],
            onChanged: (val) => setState(() => _selectedProtocol = val),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _nameCtrl,
            decoration: const InputDecoration(
              labelText: 'اسم الشاشة (اختياري - مثلاً: شاشة الصالة)',
              border: OutlineInputBorder(),
              prefixIcon: Icon(Icons.label_outline_rounded),
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _macCtrl,
            textDirection: TextDirection.ltr,
            decoration: const InputDecoration(
              labelText: 'عنوان MAC لتشغيل الشاشة وهي مغلقة (اختياري)',
              hintText: 'AA:BB:CC:DD:EE:FF',
              border: OutlineInputBorder(),
              prefixIcon: Icon(Icons.power_settings_new_rounded),
            ),
          ),
          const SizedBox(height: 16),
          FilledButton.icon(
            onPressed: _isAddingManual ? null : _submitManualDevice,
            icon: _isAddingManual
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.link_rounded),
            label: Text(_isAddingManual ? 'جاري الفحص والاتصال...' : 'اتصال وحفظ الشاشة'),
          ),
        ],
      ),
    );
  }
}
