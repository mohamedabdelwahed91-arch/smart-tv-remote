'use strict';

(() => {
  const BRAND_META = {
    samsung: { ar: 'سامسونج', letter: 'S', color: '#2979FF' },
    toshiba: { ar: 'توشيبا', letter: 'T', color: '#FF3D57' },
    haier: { ar: 'هاير', letter: 'H', color: '#00E5FF' },
    generic: { ar: 'شاشة ذكية', letter: 'TV', color: '#AB47BC' },
  };

  const PROTOCOL_LABELS = {
    samsungTizen: 'Samsung Tizen (2016+)',
    samsungLegacy: 'Samsung Legacy (قبل 2016)',
    androidTvV2: 'Android TV / Google TV',
    vidaaMqtt: 'نظام VIDAA (توشيبا / هايسنس)',
    rokuEcp: 'نظام Roku TV',
    dlnaUpnp: 'DLNA / UPnP عام',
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

  let editTargetId = null;
  let deleteTargetId = null;
  let selectedBrandFilter = 'all';
  let showingManualForm = false;
  let pinModalAutoShown = false;
  let deferredInstallPrompt = null;
  let toastTimer = null;

  if ('serviceWorker' in navigator) {
    navigator.serviceWorker.register('/sw.js?v=1.2.0').catch(() => {});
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

  function showToast(msg) {
    const el = document.getElementById('toastNotice');
    el.textContent = msg;
    el.classList.remove('hidden');
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => el.classList.add('hidden'), 3200);
  }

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

  function normalizeMacJs(mac) {
    if (!mac) return '';
    return String(mac).replace(/[^0-9a-fA-F]/g, '').toUpperCase();
  }

  function isAlreadySaved(discDev) {
    const dMac = normalizeMacJs(discDev.macAddress);
    return appState.savedDevices.some((s) => {
      if (s.id === discDev.id) return true;
      const sMac = normalizeMacJs(s.macAddress);
      if (dMac && sMac && dMac === sMac) return true;
      if (!dMac && !sMac && s.ip === discDev.ip && s.protocol === discDev.protocol) return true;
      return false;
    });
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
    document.getElementById('activeTvName').textContent = dev
      ? dev.name
      : 'اضغط لاختيار أو تسجيل شاشة';
    document.getElementById('activeTvSub').textContent = dev
      ? `${brandInfo.ar} • ${dev.ip}${dev.modelName ? ` • ${dev.modelName}` : ''}`
      : 'سامسونج • توشيبا • هاير';

    const dot = document.getElementById('statusDot');
    dot.className = 'status-dot';
    if (appState.connectionState === 'connected') dot.classList.add('connected');
    else if (
      ['connecting', 'awaitingPin', 'awaitingTvApproval'].includes(appState.connectionState)
    )
      dot.classList.add('pending');
    else if (appState.connectionState === 'error') dot.classList.add('error');

    // شريط التبديل الفوري بين جميع الشاشات المسجلة دائماً (أكثر من سامسونج + توشيبا + هاير)
    renderQuickSavedBar();

    // بروتوكول الاتصال واسم الشاشة والتشغيل التلقائي في تبويب الإعدادات
    document.getElementById('currentTvCustomName').textContent = dev
      ? `${dev.name} (${brandInfo.ar} • ${dev.ip})`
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

    renderBanner();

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

    renderDeviceLists();
    renderQrModal();
  }

  function renderQuickSavedBar() {
    const bar = document.getElementById('quickSavedBar');
    const saved = appState.savedDevices || [];

    const pillsHtml = saved
      .map((d) => {
        const b = BRAND_META[d.brand] || BRAND_META.generic;
        const isActive = appState.activeDevice?.id === d.id;
        const st = appState.deviceStates?.[d.id];
        const dotCls =
          st === 'connected'
            ? 'online'
            : ['connecting', 'awaitingPin', 'awaitingTvApproval'].includes(st)
            ? 'pending'
            : '';
        return `
          <button class="saved-tv-chip ${isActive ? 'active' : ''}" data-quick-id="${escapeHtml(d.id)}" type="button" title="${escapeHtml(b.ar + ' • ' + d.ip)}">
            <span class="brand-tag" style="background:${b.color}33;color:${b.color}">${b.letter}</span>
            <span class="mini-dot ${dotCls}"></span>
            <span>${escapeHtml(d.name)}</span>
          </button>
        `;
      })
      .join('');

    bar.innerHTML =
      pillsHtml +
      `<button id="btnQuickAddTv" class="saved-tv-chip add-tv-chip" type="button">＋ تسجيل جهاز</button>`;

    bar.querySelectorAll('[data-quick-id]').forEach((chip) => {
      chip.addEventListener('click', () => {
        vibrate(15);
        apiPost('/api/connect', { deviceId: chip.getAttribute('data-quick-id') });
      });
    });

    const addBtn = document.getElementById('btnQuickAddTv');
    if (addBtn) {
      addBtn.addEventListener('click', () => {
        openDevicesModal(true);
      });
    }
  }

  function renderBanner() {
    const banner = document.getElementById('statusBanner');
    const st = appState.connectionState;

    if (st === 'awaitingTvApproval') {
      banner.className = 'status-banner';
      banner.innerHTML = `
        <span>📺 انظر إلى شاشة سامسونج (${escapeHtml(appState.activeDevice?.name || '')}) واضغط <b>"سماح / Allow"</b> بالريموت الأصلي (أول مرة فقط وسيُحفظ للأبد).</span>
      `;
      return;
    }

    if (st === 'awaitingPin') {
      const isVidaa = appState.activeDevice?.protocol === 'vidaaMqtt';
      banner.className = 'status-banner warn';
      banner.innerHTML = `
        <span>🔑 ${
          isVidaa
            ? 'أدخل كود الـ 4 أرقام لتفعيل الأسهم والقنوات (الصوت ويوتيوب ونتفليكس والطاقة شغالين فوراً!).'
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
          ${
            appState.activeDevice
              ? '<button class="banner-btn" id="btnBannerProto" type="button">تغيير النظام</button>'
              : ''
          }
          <button class="banner-btn" id="btnBannerRetry" type="button">إعادة المحاولة</button>
        </div>
      `;
      const retry = document.getElementById('btnBannerRetry');
      if (retry) retry.onclick = () => apiPost('/api/reconnect');
      const proto = document.getElementById('btnBannerProto');
      if (proto)
        proto.onclick = () => document.getElementById('modalProtocol').classList.remove('hidden');
      return;
    }

    banner.className = 'status-banner hidden';
  }

  function updateBrandFilterCounts() {
    const allCount = appState.savedDevices.length;
    const countBy = (b) => appState.savedDevices.filter((d) => d.brand === b).length;
    const setChip = (id, label, c) => {
      const el = document.getElementById(id);
      if (el) el.textContent = c > 0 ? `${label} (${c})` : label;
    };
    setChip('chipBrandAll', 'الكل', allCount);
    setChip('chipBrandSamsung', 'سامسونج', countBy('samsung'));
    setChip('chipBrandToshiba', 'توشيبا', countBy('toshiba'));
    setChip('chipBrandHaier', 'هاير', countBy('haier'));
  }

  function renderDeviceLists() {
    updateBrandFilterCounts();

    const spinner = document.getElementById('scanSpinner');
    spinner.classList.toggle('hidden', !appState.isScanning);

    const savedList = document.getElementById('savedDevicesList');
    const savedBadge = document.getElementById('savedCountBadge');
    const filteredSaved = appState.savedDevices.filter(
      (d) => selectedBrandFilter === 'all' || d.brand === selectedBrandFilter
    );
    savedBadge.textContent = String(filteredSaved.length);

    if (filteredSaved.length > 0) {
      savedList.innerHTML = filteredSaved.map((d) => deviceCardHtml(d, true)).join('');
    } else {
      savedList.innerHTML = `
        <div class="empty-box">
          لا توجد شاشات مسجلة في هذا التصنيف بعد. اضغط <b>"+ تسجيل جهاز جديد"</b> بالأعلى أو اختر شاشة من نتائج فحص الشبكة بالأسفل لحفظها بشكل دائم.
        </div>
      `;
    }

    // إظهار الشاشات المكتشفة الجديدة غير المسجلة بعد (بدون تكرار مربك مع القائمة المحفوظة!)
    const discList = document.getElementById('discoveredDevicesList');
    const newDiscovered = appState.discoveredDevices.filter(
      (d) =>
        !isAlreadySaved(d) &&
        (selectedBrandFilter === 'all' || d.brand === selectedBrandFilter)
    );

    if (newDiscovered.length === 0) {
      const anyMatchedSavedOnline = appState.discoveredDevices.filter(
        (d) =>
          isAlreadySaved(d) &&
          (selectedBrandFilter === 'all' || d.brand === selectedBrandFilter)
      ).length;

      discList.innerHTML = `
        <div class="empty-box">
          ${
            appState.isScanning
              ? '📡 جاري مسح جميع عناوين الـ Wi-Fi لاكتشاف كل شاشات سامسونج وتوشيبا وهاير...'
              : anyMatchedSavedOnline > 0
              ? `✅ جميع الشاشات المكتشفة حالياً على الشبكة (${anyMatchedSavedOnline}) مسجلة ومحفوظة بالفعل في قائمة <b>"أجهزتي المسجلة دائماً"</b> بالأعلى. لتسجيل شاشة إضافية مغلقة حالياً اضغط <b>"+ تسجيل جهاز جديد"</b>.`
              : 'لا توجد شاشات جديدة غير مسجلة مفتوحة حالياً. اضغط <b>"🔄 فحص الشبكة"</b> عند فتح الشاشة، أو اضغط <b>"+ تسجيل جهاز جديد"</b> لتسجيلها بالـ IP بشكل دائم حتى وهي مغلقة.'
          }
        </div>
      `;
    } else {
      discList.innerHTML = newDiscovered.map((d) => deviceCardHtml(d, false)).join('');
    }

    // ربط الأحداث لبطاقات الشاشات
    document.querySelectorAll('.device-card').forEach((card) => {
      card.addEventListener('click', (e) => {
        if (
          e.target.closest('.del-btn') ||
          e.target.closest('.edit-btn') ||
          e.target.closest('.reg-btn')
        ) {
          return;
        }
        const id = card.getAttribute('data-id');
        apiPost('/api/connect', { deviceId: id });
        document.getElementById('sheetDevices').classList.add('hidden');
      });
    });

    document.querySelectorAll('.reg-btn').forEach((btn) => {
      btn.addEventListener('click', async (e) => {
        e.stopPropagation();
        const id = btn.getAttribute('data-reg');
        const res = await apiPost('/api/register-device', { deviceId: id, connectNow: false });
        if (res.ok) {
          showToast('✅ تم تسجيل الشاشة وحفظها بشكل دائم في أجهزتي!');
        }
      });
    });

    document.querySelectorAll('.edit-btn').forEach((btn) => {
      btn.addEventListener('click', (e) => {
        e.stopPropagation();
        const id = btn.getAttribute('data-edit');
        const dev =
          appState.savedDevices.find((d) => d.id === id) ||
          appState.discoveredDevices.find((d) => d.id === id);
        if (dev) openEditDeviceModal(dev);
      });
    });

    document.querySelectorAll('.del-btn').forEach((btn) => {
      btn.addEventListener('click', (e) => {
        e.stopPropagation();
        const id = btn.getAttribute('data-del');
        const dev = appState.savedDevices.find((d) => d.id === id);
        deleteTargetId = id;
        document.getElementById('deleteConfirmText').textContent = dev
          ? `هل تريد إزالة "${dev.name}" (${dev.ip}) من قائمة أجهزتك المسجلة دائماً؟`
          : 'هل تريد إزالة هذه الشاشة من أجهزتك المسجلة؟';
        document.getElementById('modalConfirmDelete').classList.remove('hidden');
      });
    });
  }

  function deviceCardHtml(dev, isSaved) {
    const b = BRAND_META[dev.brand] || BRAND_META.generic;
    const isActive = appState.activeDevice?.id === dev.id;
    const st = appState.deviceStates?.[dev.id];
    const statusPill =
      st === 'connected'
        ? '<span class="live-pill online">🟢 متصل الآن</span>'
        : isSaved
        ? `<span class="live-pill pinned">📌 مسجل دائماً</span>${
            dev.isPaired ? '<span class="live-pill standby">مقترن</span>' : ''
          }`
        : '';

    return `
      <div class="device-card ${isActive ? 'active' : ''}" data-id="${escapeHtml(dev.id)}">
        <div class="brand-avatar" style="color:${b.color};background:${b.color}26">${b.letter}</div>
        <div class="device-info">
          <div class="device-name">${escapeHtml(dev.name)} ${statusPill}</div>
          <div class="device-meta">${b.ar} • ${escapeHtml(dev.ip)}${
      dev.macAddress ? ` • ${escapeHtml(dev.macAddress)}` : ''
    } • ${escapeHtml(PROTOCOL_LABELS[dev.protocol] || dev.protocol)}</div>
        </div>
        <div class="card-actions">
          ${
            !isSaved
              ? `<button class="reg-btn" data-reg="${escapeHtml(dev.id)}" type="button">📌 تسجيل دائم</button>`
              : ''
          }
          <button class="edit-btn" data-edit="${escapeHtml(dev.id)}" type="button" title="تعديل / تسمية">✏️</button>
          ${
            isSaved
              ? `<button class="del-btn" data-del="${escapeHtml(dev.id)}" type="button" title="حذف">🗑️</button>`
              : ''
          }
        </div>
      </div>
    `;
  }

  function openEditDeviceModal(dev) {
    editTargetId = dev.id;
    document.getElementById('inputRenameTv').value = dev.name || '';
    document.getElementById('editTvBrand').value = dev.brand || 'samsung';
    document.getElementById('editTvIp').value = dev.ip || '';
    document.getElementById('editTvMac').value = dev.macAddress || '';
    document.getElementById('modalRename').classList.remove('hidden');
    setTimeout(() => {
      const inp = document.getElementById('inputRenameTv');
      inp.focus();
      inp.select();
    }, 50);
  }

  function openDevicesModal(openManual = false) {
    showingManualForm = Boolean(openManual);
    document.getElementById('manualAddForm').classList.toggle('hidden', !showingManualForm);
    document.getElementById('autoScanView').classList.toggle('hidden', showingManualForm);
    document.getElementById('btnToggleManual').textContent = showingManualForm
      ? '📺 أجهزتي والبحث'
      : '+ تسجيل جهاز جديد';
    document.getElementById('sheetDevices').classList.remove('hidden');
    if (!showingManualForm && !appState.isScanning && appState.discoveredDevices.length === 0) {
      apiPost('/api/scan');
    }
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
  document.getElementById('btnOpenDevices').addEventListener('click', () => openDevicesModal(false));
  document.getElementById('btnOpenManageDevices').addEventListener('click', () =>
    openDevicesModal(false)
  );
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
    openDevicesModal(!showingManualForm);
  });

  document.querySelectorAll('.add-room-preset').forEach((chip) => {
    chip.addEventListener('click', () => {
      document.getElementById('manName').value = chip.getAttribute('data-room');
      document.getElementById('manName').focus();
    });
  });

  async function submitManualRegistration(saveOnly) {
    const ip = document.getElementById('manIp').value.trim();
    if (!/^\d{1,3}(\.\d{1,3}){3}$/.test(ip)) {
      showToast('⚠️ أدخل عنوان IP صحيح للشاشة (مثلاً: 192.168.8.155)');
      return;
    }
    const btnConnect = document.getElementById('btnSubmitManual');
    const btnSave = document.getElementById('btnSaveOnlyManual');
    btnConnect.disabled = true;
    btnSave.disabled = true;

    const res = await apiPost('/api/add-manual', {
      brand: document.getElementById('manBrand').value,
      ip,
      protocol: document.getElementById('manProtocol').value,
      name: document.getElementById('manName').value,
      macAddress: document.getElementById('manMac').value,
      saveOnly,
    });

    btnConnect.disabled = false;
    btnSave.disabled = false;

    if (res.ok) {
      document.getElementById('manIp').value = '';
      document.getElementById('manName').value = '';
      document.getElementById('manMac').value = '';
      showToast('✅ تم تسجيل الشاشة وحفظها بشكل دائم في أجهزتي!');
      if (saveOnly) {
        openDevicesModal(false);
      } else {
        document.getElementById('sheetDevices').classList.add('hidden');
      }
    }
  }

  document.getElementById('manualAddForm').addEventListener('submit', (e) => {
    e.preventDefault();
    submitManualRegistration(false);
  });

  document.getElementById('btnSaveOnlyManual').addEventListener('click', () => {
    submitManualRegistration(true);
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
      openDevicesModal(false);
      return;
    }
    openEditDeviceModal(appState.activeDevice);
  });

  document.querySelectorAll('.preset-name-btn').forEach((chip) => {
    chip.addEventListener('click', () => {
      document.getElementById('inputRenameTv').value = chip.getAttribute('data-preset');
      document.getElementById('inputRenameTv').focus();
    });
  });

  document.getElementById('btnSaveRename').addEventListener('click', async () => {
    const newName = document.getElementById('inputRenameTv').value.trim();
    if (!newName || !editTargetId) return;
    const res = await apiPost('/api/update-device', {
      id: editTargetId,
      name: newName,
      brand: document.getElementById('editTvBrand').value,
      ip: document.getElementById('editTvIp').value.trim(),
      macAddress: document.getElementById('editTvMac').value.trim(),
    });
    document.getElementById('modalRename').classList.add('hidden');
    if (res.ok) {
      showToast('✅ تم حفظ بيانات الشاشة بشكل دائم!');
    }
  });

  document.getElementById('inputRenameTv').addEventListener('keydown', (e) => {
    if (e.key === 'Enter') document.getElementById('btnSaveRename').click();
  });

  document.getElementById('btnConfirmDelete').addEventListener('click', async () => {
    if (!deleteTargetId) return;
    await apiPost('/api/delete-device', { id: deleteTargetId });
    deleteTargetId = null;
    document.getElementById('modalConfirmDelete').classList.add('hidden');
    showToast('🗑️ تم حذف الشاشة من أجهزتك المسجلة.');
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
