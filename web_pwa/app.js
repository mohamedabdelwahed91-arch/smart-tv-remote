'use strict';

(() => {
  const BRAND_META = {
    samsung: { ar: 'سامسونج', letter: 'S', color: '#2979FF' },
    toshiba: { ar: 'توشيبا', letter: 'T', color: '#FF3D57' },
    haier: { ar: 'هاير', letter: 'H', color: '#00E5FF' },
    generic: { ar: 'شاشة ذكية', letter: 'TV', color: '#AB47BC' },
  };

  const PROTOCOL_LABELS = {
    samsungTizen: 'Samsung Tizen (شاشات سامسونج 2016+)',
    samsungLegacy: 'Samsung Legacy (سامسونج قبل 2016)',
    androidTvV2: 'Android TV / Google TV (توشيبا وهاير)',
    vidaaMqtt: 'نظام VIDAA (توشيبا / هايسنس)',
    rokuEcp: 'نظام Roku TV',
    dlnaUpnp: 'DLNA / UPnP عام (صوت وميديا)',
  };

  let appState = {
    activeDevice: null,
    connectionState: 'disconnected',
    errorMessage: null,
    deviceStates: {},
    savedDevices: [],
    discoveredDevices: [],
    isScanning: false,
    autoStartEnabled: false,
    phoneUrls: [],
    primaryUrl: '',
    qrSvg: null,
  };

  let renameTargetId = null;

  let selectedBrandFilter = 'all';
  let showingManualForm = false;
  let pinModalAutoShown = false;
  let deferredInstallPrompt = null;

  // تسجيل Service Worker لتفعيل تثبيت الـ PWA كتطبيق موبايل مستقل
  if ('serviceWorker' in navigator) {
    navigator.serviceWorker.register('/sw.js').catch(() => {});
  }

  window.addEventListener('beforeinstallprompt', (e) => {
    e.preventDefault();
    deferredInstallPrompt = e;
    document.getElementById('btnInstallPwa').classList.remove('hidden');
  });

  document.getElementById('btnInstallPwa').addEventListener('click', async () => {
    if (!deferredInstallPrompt) return;
    deferredInstallPrompt.prompt();
    await deferredInstallPrompt.userChoice;
    deferredInstallPrompt = null;
    document.getElementById('btnInstallPwa').classList.add('hidden');
  });

  function vibrate(ms = 16) {
    if (document.getElementById('chkHaptic').checked && navigator.vibrate) {
      try { navigator.vibrate(ms); } catch (_) {}
    }
  }

  async function apiPost(endpoint, payload = {}) {
    try {
      const res = await fetch(endpoint, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(payload),
      });
      return await res.json();
    } catch (_) {
      return { ok: false };
    }
  }

  // ---------------------------------------------------------------------------
  // التزامن اللحظي مع السيرفر عبر Server-Sent Events
  // ---------------------------------------------------------------------------
  function connectEventStream() {
    const es = new EventSource('/api/events');
    es.onmessage = (ev) => {
      try {
        const next = JSON.parse(ev.data);
        appState = next;
        renderState();
      } catch (_) {}
    };
    es.onerror = () => {
      es.close();
      setTimeout(connectEventStream, 2000);
    };
  }

  function renderState() {
    const dev = appState.activeDevice;
    const brandInfo = BRAND_META[dev?.brand] || BRAND_META.haier;

    document.documentElement.style.setProperty('--accent', brandInfo.color);
    document.documentElement.style.setProperty('--accent-glow', `${brandInfo.color}40`);

    // الشريط العلوي
    document.getElementById('activeTvName').textContent =
      dev ? dev.name : 'اضغط لاختيار شاشة على الواي فاي';
    document.getElementById('activeTvSub').textContent = dev
      ? `${brandInfo.ar} • ${dev.ip}`
      : 'سامسونج • توشيبا • هاير';

    const dot = document.getElementById('statusDot');
    dot.className = 'status-dot';
    if (appState.connectionState === 'connected') dot.classList.add('connected');
    else if (['connecting', 'awaitingPin', 'awaitingTvApproval'].includes(appState.connectionState))
      dot.classList.add('pending');
    else if (appState.connectionState === 'error') dot.classList.add('error');

    // بروتوكول الاتصال واسم الشاشة والتشغيل التلقائي في تبويب الإعدادات
    document.getElementById('currentTvCustomName').textContent = dev
      ? `${dev.name} (${dev.ip})`
      : 'لم يتم اختيار شاشة بعد';
    document.getElementById('currentProtocolLabel').textContent = dev
      ? PROTOCOL_LABELS[dev.protocol] || dev.protocol
      : 'لم يتم اختيار شاشة بعد';
    document.getElementById('chkAutoStart').checked = Boolean(appState.autoStartEnabled);

    if (typeof appState.currentVolume === 'number') {
      const rng = document.getElementById('rangeVolume');
      const lbl = document.getElementById('lblVolumeVal');
      if (document.activeElement !== rng) {
        rng.value = String(appState.currentVolume);
      }
      lbl.textContent = String(appState.currentVolume);
    }

    // شريط التنبيهات
    renderBanner();

    // فتح نافذة الـ PIN تلقائياً عند طلب الشاشة للكود
    if (appState.connectionState === 'awaitingPin') {
      const isAtv = dev?.protocol === 'androidTvV2';
      document.getElementById('pinTitle').textContent = isAtv
        ? '🔑 كود اقتران Android TV'
        : '🔑 كود اقتران شاشة VIDAA';
      document.getElementById('pinDesc').textContent = isAtv
        ? 'أدخل الكود المكون من 6 حروف/أرقام (0-9 و A-F) الظاهر الآن على شاشة التلفزيون:'
        : 'أدخل الكود المكون من 4 أرقام الظاهر الآن على شاشة التلفزيون:';
      const pinInput = document.getElementById('inputPin');
      pinInput.maxLength = isAtv ? 6 : 4;
      pinInput.placeholder = isAtv ? 'A1B2C3' : '1234';
      pinInput.setAttribute('inputmode', isAtv ? 'text' : 'numeric');

      const pinErr = document.getElementById('pinError');
      if (appState.errorMessage) {
        pinErr.textContent = appState.errorMessage;
        pinErr.classList.remove('hidden');
      } else {
        pinErr.classList.add('hidden');
      }

      if (!pinModalAutoShown) {
        pinModalAutoShown = true;
        pinInput.value = '';
        document.getElementById('modalPin').classList.remove('hidden');
        pinInput.focus();
      }
    } else {
      pinModalAutoShown = false;
      document.getElementById('modalPin').classList.add('hidden');
    }

    // تحديث قوائم الشاشات ورمز الـ QR
    renderDeviceLists();
    renderQrModal();
  }

  function renderBanner() {
    const banner = document.getElementById('statusBanner');
    const st = appState.connectionState;

    if (st === 'awaitingTvApproval') {
      banner.className = 'status-banner';
      banner.innerHTML = `
        <span>📺 انظر إلى شاشة سامسونج الآن واضغط <b>"سماح / Allow"</b> بالريموت الأصلي (أول مرة فقط).</span>
      `;
      return;
    }

    if (st === 'awaitingPin') {
      const isVidaa = appState.activeDevice?.protocol === 'vidaaMqtt';
      banner.className = 'status-banner warn';
      banner.innerHTML = `
        <span>🔑 ${
          isVidaa
            ? 'أدخل كود الـ 4 أرقام لتفعيل الأسهم والقنوات (الصوت ويوتيوب ونتفليكس والطاقة شغالين فوراً بدون كود!).'
            : 'الشاشة تعرض كود PIN للاقتران حالياً.'
        }</span>
        <div class="banner-actions">
          <button class="banner-btn" id="btnReopenPin" type="button">إدخال الكود</button>
        </div>
      `;
      document.getElementById('btnReopenPin').onclick = () =>
        document.getElementById('modalPin').classList.remove('hidden');
      return;
    }

    if (st === 'error' && appState.errorMessage) {
      banner.className = 'status-banner error';
      banner.innerHTML = `
        <span>⚠️ ${escapeHtml(appState.errorMessage)}</span>
        <div class="banner-actions">
          ${appState.activeDevice ? '<button class="banner-btn" id="btnBannerProto" type="button">تغيير النظام</button>' : ''}
          <button class="banner-btn" id="btnBannerRetry" type="button">إعادة المحاولة</button>
        </div>
      `;
      const retry = document.getElementById('btnBannerRetry');
      if (retry) retry.onclick = () => apiPost('/api/reconnect');
      const proto = document.getElementById('btnBannerProto');
      if (proto) proto.onclick = () => document.getElementById('modalProtocol').classList.remove('hidden');
      return;
    }

    banner.className = 'status-banner hidden';
  }

  function renderDeviceLists() {
    const spinner = document.getElementById('scanSpinner');
    spinner.classList.toggle('hidden', !appState.isScanning);

    const savedSec = document.getElementById('savedDevicesSection');
    const savedList = document.getElementById('savedDevicesList');
    const filteredSaved = appState.savedDevices.filter(
      (d) => selectedBrandFilter === 'all' || d.brand === selectedBrandFilter
    );

    if (filteredSaved.length > 0) {
      savedSec.classList.remove('hidden');
      savedList.innerHTML = filteredSaved.map((d) => deviceCardHtml(d, true)).join('');
    } else {
      savedSec.classList.add('hidden');
    }

    const discList = document.getElementById('discoveredDevicesList');
    const filteredDisc = appState.discoveredDevices.filter(
      (d) => selectedBrandFilter === 'all' || d.brand === selectedBrandFilter
    );

    if (filteredDisc.length === 0) {
      discList.innerHTML = `
        <div class="empty-box">
          ${
            appState.isScanning
              ? '📡 جاري فحص شبكة الواي فاي للعثور على شاشات سامسونج وتوشيبا وهاير...'
              : 'لم تظهر الشاشة تلقائياً؟ تأكد أن الشاشة مفتوحة ومتصلة بنفس الراوتر، أو اضغط <b>"+ إضافة بـ IP"</b> بالأعلى لإدخال عنوانها مباشرة.'
          }
        </div>
      `;
    } else {
      discList.innerHTML = filteredDisc.map((d) => deviceCardHtml(d, false)).join('');
    }

    // ربط الأحداث لبطاقات الشاشات
    document.querySelectorAll('.device-card').forEach((card) => {
      card.addEventListener('click', (e) => {
        if (e.target.closest('.del-btn') || e.target.closest('.edit-btn')) return;
        const id = card.getAttribute('data-id');
        apiPost('/api/connect', { deviceId: id });
        document.getElementById('sheetDevices').classList.add('hidden');
      });
    });

    document.querySelectorAll('.edit-btn').forEach((btn) => {
      btn.addEventListener('click', (e) => {
        e.stopPropagation();
        const id = btn.getAttribute('data-edit');
        const currentName = btn.getAttribute('data-name') || '';
        openRenameModal(id, currentName);
      });
    });

    document.querySelectorAll('.del-btn').forEach((btn) => {
      btn.addEventListener('click', (e) => {
        e.stopPropagation();
        apiPost('/api/delete-device', { id: btn.getAttribute('data-del') });
      });
    });
  }

  function deviceCardHtml(dev, isSaved) {
    const b = BRAND_META[dev.brand] || BRAND_META.generic;
    const isActive = appState.activeDevice?.id === dev.id;
    const st = appState.deviceStates?.[dev.id];
    const statusPill =
      st === 'connected'
        ? '<span class="live-pill online">متصل دائماً</span>'
        : dev.isPaired
        ? '<span class="live-pill standby">وضع استعداد</span>'
        : '';

    return `
      <div class="device-card ${isActive ? 'active' : ''}" data-id="${escapeHtml(dev.id)}">
        <div class="brand-avatar" style="color:${b.color};background:${b.color}26">${b.letter}</div>
        <div class="device-info">
          <div class="device-name">${escapeHtml(dev.name)} ${statusPill}</div>
          <div class="device-meta">${b.ar} • ${escapeHtml(dev.ip)} • ${escapeHtml(PROTOCOL_LABELS[dev.protocol] || dev.protocol)}</div>
        </div>
        <div class="card-actions">
          <button class="edit-btn" data-edit="${escapeHtml(dev.id)}" data-name="${escapeHtml(dev.name)}" type="button" title="تسمية الشاشة">✏️</button>
          ${isSaved ? `<button class="del-btn" data-del="${escapeHtml(dev.id)}" type="button" title="حذف">🗑️</button>` : ''}
        </div>
      </div>
    `;
  }

  function openRenameModal(deviceId, currentName) {
    renameTargetId = deviceId;
    const inp = document.getElementById('inputRenameTv');
    inp.value = currentName || '';
    document.getElementById('modalRename').classList.remove('hidden');
    setTimeout(() => {
      inp.focus();
      inp.select();
    }, 50);
  }

  function renderQrModal() {
    const qrBox = document.getElementById('qrContainer');
    if (appState.qrSvg) {
      qrBox.innerHTML = appState.qrSvg;
    }
    const urlBox = document.getElementById('phoneUrlList');
    if (appState.phoneUrls?.length) {
      urlBox.innerHTML = appState.phoneUrls.map((u) => `<div>${escapeHtml(u.url)}</div>`).join('');
    } else {
      urlBox.textContent = appState.primaryUrl || window.location.origin;
    }
  }

  function escapeHtml(s) {
    return String(s || '')
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;');
  }

  // ---------------------------------------------------------------------------
  // أزرار الريموت (مع دعم التكرار التلقائي عند الضغط المطول للصوت والأسهم)
  // ---------------------------------------------------------------------------
  function sendRemoteKey(key) {
    vibrate(15);
    apiPost('/api/key', { key });
  }

  document.querySelectorAll('[data-key]').forEach((btn) => {
    const key = btn.getAttribute('data-key');
    const canRepeat = btn.getAttribute('data-repeat') === 'true';
    let repeatTimer = null;

    const stopRepeat = () => {
      if (repeatTimer) {
        clearInterval(repeatTimer);
        repeatTimer = null;
      }
    };

    btn.addEventListener('pointerdown', (e) => {
      e.preventDefault();
      sendRemoteKey(key);
      if (canRepeat) {
        stopRepeat();
        repeatTimer = setInterval(() => sendRemoteKey(key), 175);
      }
    });

    btn.addEventListener('pointerup', stopRepeat);
    btn.addEventListener('pointercancel', stopRepeat);
    btn.addEventListener('pointerleave', stopRepeat);
  });

  // اختصارات التطبيقات والمداخل وشريط الصوت المباشر
  document.querySelectorAll('[data-app]').forEach((btn) => {
    btn.addEventListener('click', () => {
      vibrate(25);
      apiPost('/api/app', { app: btn.getAttribute('data-app') });
    });
  });

  document.querySelectorAll('[data-source]').forEach((btn) => {
    btn.addEventListener('click', () => {
      vibrate(20);
      apiPost('/api/source', { source: btn.getAttribute('data-source') });
    });
  });

  (() => {
    const rng = document.getElementById('rangeVolume');
    const lbl = document.getElementById('lblVolumeVal');
    let volTimer = null;
    rng.addEventListener('input', () => {
      lbl.textContent = rng.value;
      clearTimeout(volTimer);
      volTimer = setTimeout(() => {
        apiPost('/api/volume', { volume: Number(rng.value) });
      }, 110);
    });
  })();

  // التبويبات
  document.querySelectorAll('.tab-btn').forEach((tab) => {
    tab.addEventListener('click', () => {
      document.querySelectorAll('.tab-btn').forEach((t) => t.classList.remove('active'));
      document.querySelectorAll('.tab-panel').forEach((p) => p.classList.remove('active'));
      tab.classList.add('active');
      document.getElementById(`tab-${tab.getAttribute('data-tab')}`).classList.add('active');
    });
  });

  // لوحة اللمس (Swipe & Tap Touchpad)
  (() => {
    const pad = document.getElementById('touchpadSurface');
    const ripple = document.getElementById('touchRipple');
    let startX = 0;
    let startY = 0;
    let accX = 0;
    let accY = 0;
    let moved = false;
    let activePointer = null;
    const THRESHOLD = 40;

    pad.addEventListener('pointerdown', (e) => {
      activePointer = e.pointerId;
      pad.setPointerCapture(e.pointerId);
      const rect = pad.getBoundingClientRect();
      startX = e.clientX;
      startY = e.clientY;
      accX = 0;
      accY = 0;
      moved = false;
      ripple.style.left = `${e.clientX - rect.left}px`;
      ripple.style.top = `${e.clientY - rect.top}px`;
      ripple.classList.remove('hidden');
    });

    pad.addEventListener('pointermove', (e) => {
      if (e.pointerId !== activePointer) return;
      const rect = pad.getBoundingClientRect();
      ripple.style.left = `${e.clientX - rect.left}px`;
      ripple.style.top = `${e.clientY - rect.top}px`;

      const dx = e.clientX - startX;
      const dy = e.clientY - startY;
      startX = e.clientX;
      startY = e.clientY;
      accX += dx;
      accY += dy;

      if (Math.abs(accX) >= THRESHOLD || Math.abs(accY) >= THRESHOLD) {
        moved = true;
        if (Math.abs(accX) > Math.abs(accY)) {
          sendRemoteKey(accX > 0 ? 'right' : 'left');
        } else {
          sendRemoteKey(accY > 0 ? 'down' : 'up');
        }
        accX = 0;
        accY = 0;
      }
    });

    const endTouch = (e) => {
      if (e.pointerId !== activePointer) return;
      ripple.classList.add('hidden');
      if (!moved) sendRemoteKey('ok');
      activePointer = null;
    };

    pad.addEventListener('pointerup', endTouch);
    pad.addEventListener('pointercancel', endTouch);
  })();

  // النوافذ المنبثقة
  document.getElementById('btnOpenDevices').addEventListener('click', () => {
    document.getElementById('sheetDevices').classList.remove('hidden');
    if (!appState.isScanning && appState.discoveredDevices.length === 0) {
      apiPost('/api/scan');
    }
  });

  document.getElementById('btnRescan').addEventListener('click', () => apiPost('/api/scan'));

  document.querySelectorAll('.chip[data-brand]').forEach((chip) => {
    chip.addEventListener('click', () => {
      document.querySelectorAll('.chip[data-brand]').forEach((c) => c.classList.remove('active'));
      chip.classList.add('active');
      selectedBrandFilter = chip.getAttribute('data-brand');
      renderDeviceLists();
    });
  });

  document.getElementById('btnToggleManual').addEventListener('click', () => {
    showingManualForm = !showingManualForm;
    document.getElementById('manualAddForm').classList.toggle('hidden', !showingManualForm);
    document.getElementById('autoScanView').classList.toggle('hidden', showingManualForm);
    document.getElementById('btnToggleManual').textContent = showingManualForm
      ? '📡 البحث التلقائي'
      : '+ إضافة بـ IP';
  });

  document.getElementById('manualAddForm').addEventListener('submit', async (e) => {
    e.preventDefault();
    const btn = document.getElementById('btnSubmitManual');
    btn.disabled = true;
    btn.textContent = 'جاري الفحص والاتصال...';
    const res = await apiPost('/api/add-manual', {
      brand: document.getElementById('manBrand').value,
      ip: document.getElementById('manIp').value,
      protocol: document.getElementById('manProtocol').value,
      name: document.getElementById('manName').value,
      macAddress: document.getElementById('manMac').value,
    });
    btn.disabled = false;
    btn.textContent = 'اتصال وحفظ الشاشة';
    if (res.ok) {
      document.getElementById('sheetDevices').classList.add('hidden');
    }
  });

  function normalizePinDigits(val) {
    return String(val || '')
      .replace(/[٠-٩]/g, (d) => String(d.charCodeAt(0) - 0x0660))
      .replace(/[۰-۹]/g, (d) => String(d.charCodeAt(0) - 0x06f0))
      .trim();
  }

  document.getElementById('btnSubmitPin').addEventListener('click', async () => {
    const pinInput = document.getElementById('inputPin');
    const pin = normalizePinDigits(pinInput.value);
    if (!pin) return;
    const btn = document.getElementById('btnSubmitPin');
    btn.disabled = true;
    btn.textContent = 'جاري التأكيد...';
    await apiPost('/api/pin', { pin });
    btn.disabled = false;
    btn.textContent = 'تأكيد الاقتران';
  });

  document.getElementById('btnRefreshPin').addEventListener('click', async () => {
    document.getElementById('inputPin').value = '';
    document.getElementById('pinError').classList.add('hidden');
    await apiPost('/api/refresh-pin');
  });

  document.getElementById('inputPin').addEventListener('keydown', (e) => {
    if (e.key === 'Enter') document.getElementById('btnSubmitPin').click();
  });

  document.getElementById('btnKeyboard').addEventListener('click', () => {
    document.getElementById('modalKeyboard').classList.remove('hidden');
    document.getElementById('inputKeyboardText').focus();
  });

  document.getElementById('btnSendText').addEventListener('click', () => {
    const txt = document.getElementById('inputKeyboardText').value;
    if (txt) apiPost('/api/text', { text: txt });
    document.getElementById('inputKeyboardText').value = '';
    document.getElementById('modalKeyboard').classList.add('hidden');
  });

  document.getElementById('btnChangeProtocol').addEventListener('click', () => {
    document.getElementById('modalProtocol').classList.remove('hidden');
  });

  document.querySelectorAll('.proto-opt').forEach((btn) => {
    btn.addEventListener('click', () => {
      apiPost('/api/switch-protocol', { protocol: btn.getAttribute('data-proto') });
      document.getElementById('modalProtocol').classList.add('hidden');
    });
  });

  document.getElementById('btnRenameActiveTv').addEventListener('click', () => {
    if (!appState.activeDevice) {
      document.getElementById('sheetDevices').classList.remove('hidden');
      return;
    }
    openRenameModal(appState.activeDevice.id, appState.activeDevice.name);
  });

  document.querySelectorAll('.preset-name-btn').forEach((chip) => {
    chip.addEventListener('click', () => {
      document.getElementById('inputRenameTv').value = chip.getAttribute('data-preset');
      document.getElementById('inputRenameTv').focus();
    });
  });

  document.getElementById('btnSaveRename').addEventListener('click', async () => {
    const newName = document.getElementById('inputRenameTv').value.trim();
    if (!newName || !renameTargetId) return;
    await apiPost('/api/rename-device', { id: renameTargetId, name: newName });
    document.getElementById('modalRename').classList.add('hidden');
  });

  document.getElementById('inputRenameTv').addEventListener('keydown', (e) => {
    if (e.key === 'Enter') document.getElementById('btnSaveRename').click();
  });

  document.getElementById('chkAutoStart').addEventListener('change', (e) => {
    apiPost('/api/autostart', { enabled: e.target.checked });
  });

  document.getElementById('btnPhoneQr').addEventListener('click', () => {
    document.getElementById('modalPhoneQr').classList.remove('hidden');
  });

  document.querySelectorAll('[data-close]').forEach((btn) => {
    btn.addEventListener('click', () => {
      const id = btn.getAttribute('data-close');
      document.getElementById(id).classList.add('hidden');
    });
  });

  connectEventStream();
})();
