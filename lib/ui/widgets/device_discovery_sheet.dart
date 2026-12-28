import 'package:flutter/material.dart';

import '../../controllers/remote_controller.dart';
import '../../models/tv_brand.dart';
import '../../models/tv_device.dart';
import '../../protocols/tv_driver.dart';

/// نافذة تعديل شامل ودائم لبيانات الشاشة المحفوظة (الاسم، الغرفة، الماركة، الـ IP، الـ MAC)
Future<void> showEditTvDialog(
  BuildContext context,
  RemoteController controller,
  TvDevice device,
) async {
  final nameCtrl = TextEditingController(text: device.name);
  final ipCtrl = TextEditingController(text: device.ip);
  final macCtrl = TextEditingController(text: device.macAddress ?? '');
  var selectedBrand = device.brand;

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
      return StatefulBuilder(
        builder: (ctx, setModalState) {
          return AlertDialog(
            backgroundColor: const Color(0xFF151B2A),
            title: const Text('✏️ تعديل بيانات الشاشة المحفوظة'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text(
                    'عدّل الاسم أو الغرفة أو الماركة (تُحفظ بشكل دائم ولا تُمسح):',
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
                              nameCtrl.text = p;
                              nameCtrl.selection = TextSelection.fromPosition(
                                TextPosition(offset: p.length),
                              );
                            },
                          ),
                        )
                        .toList(),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: nameCtrl,
                    autofocus: true,
                    maxLength: 45,
                    decoration: const InputDecoration(
                      labelText: 'اسم الشاشة',
                      hintText: 'مثلاً: سامسونج الصالة',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 10),
                  DropdownButtonFormField<TvBrand>(
                    value: selectedBrand,
                    decoration: const InputDecoration(
                      labelText: 'ماركة الشاشة',
                      border: OutlineInputBorder(),
                    ),
                    items: const [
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
                        setModalState(() => selectedBrand = val);
                      }
                    },
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: ipCtrl,
                    textDirection: TextDirection.ltr,
                    keyboardType:
                        const TextInputType.numberWithOptions(decimal: true),
                    decoration: const InputDecoration(
                      labelText: 'عنوان IP الشاشة',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: macCtrl,
                    textDirection: TextDirection.ltr,
                    decoration: const InputDecoration(
                      labelText: 'عنوان MAC (للتشغيل عن بُعد والتعرف الدائم)',
                      hintText: 'AA:BB:CC:DD:EE:FF',
                      border: OutlineInputBorder(),
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: const Text('إلغاء'),
              ),
              FilledButton(
                onPressed: () {
                  if (nameCtrl.text.trim().isNotEmpty) {
                    controller.updateDeviceDetails(
                      id: device.id,
                      name: nameCtrl.text,
                      brand: selectedBrand,
                      ip: ipCtrl.text,
                      macAddress: macCtrl.text,
                    );
                    Navigator.of(ctx).pop();
                  }
                },
                child: const Text('حفظ دائم'),
              ),
            ],
          );
        },
      );
    },
  );

  nameCtrl.dispose();
  ipCtrl.dispose();
  macCtrl.dispose();
}

Future<void> showRenameTvDialog(
  BuildContext context,
  RemoteController controller,
  TvDevice device,
) =>
    showEditTvDialog(context, controller, device);

/// نافذة إدارة الأجهزة المسجلة دائماً والبحث السريع على الواي فاي وتسجيل أي عدد من الشاشات لنفس الماركة
class DeviceDiscoverySheet extends StatefulWidget {
  final RemoteController controller;
  final bool initialShowManualForm;

  const DeviceDiscoverySheet({
    super.key,
    required this.controller,
    this.initialShowManualForm = false,
  });

  @override
  State<DeviceDiscoverySheet> createState() => _DeviceDiscoverySheetState();
}

class _DeviceDiscoverySheetState extends State<DeviceDiscoverySheet> {
  TvBrand? _brandFilter;
  late bool _showManualForm;

  final TextEditingController _ipCtrl = TextEditingController();
  final TextEditingController _nameCtrl = TextEditingController();
  final TextEditingController _macCtrl = TextEditingController();
  TvBrand _selectedBrand = TvBrand.samsung;
  TvProtocol? _selectedProtocol;
  bool _isAddingManual = false;

  static const _roomPresets = [
    'شاشة الصالة',
    'شاشة غرفة النوم',
    'شاشة الليفينج',
    'شاشة الأطفال',
    'شاشة المكتب',
  ];

  @override
  void initState() {
    super.initState();
    _showManualForm = widget.initialShowManualForm;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_showManualForm &&
          !widget.controller.isScanning &&
          widget.controller.discoveredDevices.isEmpty) {
        widget.controller.startDiscovery();
      }
    });
  }

  @override
  void dispose() {
    _ipCtrl.dispose();
    _nameCtrl.dispose();
    _macCtrl.dispose();
    super.dispose();
  }

  Future<void> _submitManualDevice({required bool saveOnly}) async {
    final ip = _ipCtrl.text.trim();
    if (!RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(ip)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('أدخل عنوان IP صحيح للشاشة (مثال: 192.168.8.155)'),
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
        saveOnly: saveOnly,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('✅ تم تسجيل الشاشة وحفظها بشكل دائم في أجهزتي!'),
        ),
      );
      if (saveOnly) {
        _ipCtrl.clear();
        _nameCtrl.clear();
        _macCtrl.clear();
        setState(() => _showManualForm = false);
      } else {
        Navigator.of(context).pop();
      }
    } finally {
      if (mounted) setState(() => _isAddingManual = false);
    }
  }

  Future<void> _confirmDelete(TvDevice device) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF151B2A),
        title: const Text('🗑️ حذف الشاشة من أجهزتي؟'),
        content: Text(
          'هل تريد إزالة "${device.name}" (${device.ip}) من قائمة أجهزتك المسجلة دائماً؟',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('تراجع'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFFFF3D57),
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('حذف الشاشة'),
          ),
        ],
      ),
    );
    if (ok == true) {
      await widget.controller.removeSavedDevice(device.id);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final allSaved = widget.controller.savedDevices;
        final filteredSaved = allSaved.where((d) {
          if (_brandFilter == null) return true;
          return d.brand == _brandFilter;
        }).toList();

        final newDiscovered =
            widget.controller.unregisteredDiscoveredDevices.where((d) {
          if (_brandFilter == null) return true;
          return d.brand == _brandFilter;
        }).toList();

        return DraggableScrollableSheet(
          initialChildSize: 0.85,
          minChildSize: 0.55,
          maxChildSize: 0.95,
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
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      const Icon(Icons.tv_rounded, color: Color(0xFF00E5FF)),
                      const SizedBox(width: 10),
                      const Expanded(
                        child: Text(
                          'أجهزتي المسجلة والبحث',
                          style: TextStyle(
                            fontSize: 17.5,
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
                              ? Icons.devices_rounded
                              : Icons.add_circle_outline_rounded,
                          size: 18,
                        ),
                        label: Text(
                          _showManualForm
                              ? 'أجهزتي والبحث'
                              : '+ تسجيل جهاز جديد',
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  if (_showManualForm)
                    _buildManualAddCard()
                  else ...[
                    _buildBrandFilterChips(allSaved),
                    const SizedBox(height: 16),
                    Row(
                      children: [
                        const Text(
                          '📌 أجهزتي المسجلة دائماً (محفوظة ولا تُمسح)',
                          style: TextStyle(
                            color: Colors.white70,
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const Spacer(),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 9,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: const Color(0xFF00E5FF).withAlpha(38),
                            borderRadius: BorderRadius.circular(99),
                          ),
                          child: Text(
                            '${filteredSaved.length}',
                            style: const TextStyle(
                              color: Color(0xFF00E5FF),
                              fontSize: 11.5,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    if (filteredSaved.isEmpty)
                      Container(
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: const Color(0xFF161C2A),
                          borderRadius: BorderRadius.circular(16),
                          border: Border.all(color: Colors.white10),
                        ),
                        child: const Text(
                          'لا توجد شاشات مسجلة في هذا التصنيف بعد. اضغط "+ تسجيل جهاز جديد" بالأعلى لتسجيل أي عدد من الشاشات بشكل دائم، أو اختر شاشة من نتائج الفحص بالأسفل.',
                          style: TextStyle(
                            color: Colors.white60,
                            fontSize: 12.5,
                            height: 1.5,
                          ),
                        ),
                      )
                    else
                      ...filteredSaved.map(
                        (device) => _buildDeviceTile(
                          device,
                          isSaved: true,
                        ),
                      ),
                    const SizedBox(height: 18),
                    Row(
                      children: [
                        const Text(
                          '📡 شاشات جديدة مكتشفة على الواي فاي',
                          style: TextStyle(
                            color: Colors.white70,
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const Spacer(),
                        if (widget.controller.isScanning)
                          const Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              SizedBox(
                                width: 15,
                                height: 15,
                                child:
                                    CircularProgressIndicator(strokeWidth: 2),
                              ),
                              SizedBox(width: 6),
                              Text(
                                'جاري الفحص...',
                                style: TextStyle(
                                  color: Color(0xFF00E5FF),
                                  fontSize: 11.5,
                                ),
                              ),
                            ],
                          )
                        else
                          TextButton.icon(
                            onPressed: widget.controller.startDiscovery,
                            icon: const Icon(Icons.refresh_rounded, size: 18),
                            label: const Text('فحص الشبكة'),
                          ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    if (newDiscovered.isEmpty)
                      Container(
                        padding: const EdgeInsets.all(18),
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
                                  : Icons.check_circle_outline_rounded,
                              size: 36,
                              color: Colors.white54,
                            ),
                            const SizedBox(height: 10),
                            Text(
                              widget.controller.isScanning
                                  ? 'جاري مسح كل عناوين الـ Wi-Fi لاكتشاف جميع شاشات سامسونج وتوشيبا وهاير...'
                                  : filteredSaved.isNotEmpty
                                      ? 'جميع الشاشات المفتوحة حالياً مسجلة ومحفوظة بالفعل في قائمة "أجهزتي المسجلة دائماً" بالأعلى. لتسجيل شاشة إضافية مغلقة حالياً اضغط الزر بالأسفل.'
                                      : 'لم تظهر شاشات جديدة مفتوحة حالياً؟ تأكد أن الشاشة مفتوحة على نفس الراوتر واضغط "فحص الشبكة"، أو سجّلها مباشرة بعنوان الـ IP حتى وهي مغلقة.',
                              textAlign: TextAlign.center,
                              style: const TextStyle(
                                color: Colors.white70,
                                fontSize: 12.5,
                                height: 1.5,
                              ),
                            ),
                            const SizedBox(height: 12),
                            OutlinedButton.icon(
                              onPressed: () {
                                setState(() => _showManualForm = true);
                              },
                              icon: const Icon(
                                Icons.add_to_queue_rounded,
                                size: 18,
                              ),
                              label: const Text(
                                'تسجيل جهاز جديد بالـ IP بشكل دائم',
                              ),
                            ),
                          ],
                        ),
                      )
                    else
                      ...newDiscovered.map(
                        (d) => _buildDeviceTile(d, isSaved: false),
                      ),
                  ],
                ],
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildBrandFilterChips(List<TvDevice> allSaved) {
    int countBrand(TvBrand b) => allSaved.where((d) => d.brand == b).length;

    final items = <(String, TvBrand?, int)>[
      ('الكل', null, allSaved.length),
      ('سامسونج', TvBrand.samsung, countBrand(TvBrand.samsung)),
      ('توشيبا', TvBrand.toshiba, countBrand(TvBrand.toshiba)),
      ('هاير', TvBrand.haier, countBrand(TvBrand.haier)),
    ];

    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: items.map((item) {
          final isSelected = _brandFilter == item.$2;
          final label = item.$3 > 0 ? '${item.$1} (${item.$3})' : item.$1;
          return Padding(
            padding: const EdgeInsets.only(left: 8),
            child: ChoiceChip(
              label: Text(label),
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

  Widget _buildDeviceTile(TvDevice device, {required bool isSaved}) {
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
        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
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
        title: Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 6,
          runSpacing: 4,
          children: [
            Text(
              device.name,
              style: const TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.w700,
                fontSize: 14,
              ),
            ),
            if (isOnline)
              _statusPill('متصل الآن', const Color(0xFF00E676))
            else if (isSaved)
              _statusPill('مسجل دائماً', const Color(0xFF00E5FF)),
            if (isSaved && device.isPaired && !isOnline)
              _statusPill('مقترن', Colors.white54),
          ],
        ),
        subtitle: Padding(
          padding: const EdgeInsets.only(top: 3),
          child: Text(
            '${device.brand.arabicName} • ${device.ip}${device.macAddress != null ? ' • ${device.macAddress}' : ''}',
            style: const TextStyle(color: Colors.white60, fontSize: 11.5),
          ),
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (!isSaved)
              TextButton(
                onPressed: () async {
                  await widget.controller.registerDevicePermanently(device);
                  if (!mounted) return;
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text(
                        '✅ تم تسجيل الشاشة وحفظها بشكل دائم في أجهزتي!',
                      ),
                    ),
                  );
                },
                child: const Text(
                  '📌 تسجيل',
                  style: TextStyle(
                    color: Color(0xFF84FFFF),
                    fontWeight: FontWeight.w800,
                    fontSize: 12,
                  ),
                ),
              ),
            IconButton(
              icon: const Icon(
                Icons.edit_outlined,
                color: Colors.white60,
                size: 19,
              ),
              tooltip: 'تعديل / تسمية',
              onPressed: () =>
                  showEditTvDialog(context, widget.controller, device),
            ),
            if (isSaved)
              IconButton(
                icon: const Icon(
                  Icons.delete_outline_rounded,
                  color: Colors.white38,
                  size: 20,
                ),
                tooltip: 'حذف',
                onPressed: () => _confirmDelete(device),
              ),
          ],
        ),
      ),
    );
  }

  Widget _statusPill(String text, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: color.withAlpha(38),
        borderRadius: BorderRadius.circular(99),
      ),
      child: Text(
        text,
        style: TextStyle(
          color: color,
          fontSize: 10,
          fontWeight: FontWeight.w700,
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
            'تسجيل جهاز جديد بشكل دائم',
            style: TextStyle(
              color: Colors.white,
              fontWeight: FontWeight.w700,
              fontSize: 15,
            ),
          ),
          const SizedBox(height: 6),
          const Text(
            'سجّل أي عدد من شاشات سامسونج أو توشيبا أو هاير بأسماء غرف مختلفة (يُحفظ الجهاز حتى لو كان مغلقاً حالياً).',
            style: TextStyle(color: Colors.white60, fontSize: 12),
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: _roomPresets
                .map(
                  (p) => ActionChip(
                    label: Text(p, style: const TextStyle(fontSize: 11.5)),
                    onPressed: () {
                      _nameCtrl.text = p;
                    },
                  ),
                )
                .toList(),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _nameCtrl,
            decoration: const InputDecoration(
              labelText: 'اسم الشاشة / الغرفة (مثلاً: سامسونج الصالة)',
              border: OutlineInputBorder(),
              prefixIcon: Icon(Icons.label_outline_rounded),
            ),
          ),
          const SizedBox(height: 12),
          DropdownButtonFormField<TvBrand>(
            value: _selectedBrand,
            decoration: const InputDecoration(
              labelText: 'ماركة الشاشة',
              border: OutlineInputBorder(),
            ),
            items: const [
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
              hintText: '192.168.8.155',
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
            controller: _macCtrl,
            textDirection: TextDirection.ltr,
            decoration: const InputDecoration(
              labelText: 'عنوان MAC للتشغيل وهي مغلقة (اختياري)',
              hintText: 'AA:BB:CC:DD:EE:FF',
              border: OutlineInputBorder(),
              prefixIcon: Icon(Icons.power_settings_new_rounded),
            ),
          ),
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  onPressed: _isAddingManual
                      ? null
                      : () => _submitManualDevice(saveOnly: true),
                  child: const Text('📌 حفظ دائم فقط'),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: FilledButton.icon(
                  onPressed: _isAddingManual
                      ? null
                      : () => _submitManualDevice(saveOnly: false),
                  icon: _isAddingManual
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.link_rounded, size: 18),
                  label: Text(_isAddingManual ? 'جاري الحفظ...' : 'حفظ واتصال'),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
