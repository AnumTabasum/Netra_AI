(() => {
  const state = {
    user: null,
    activeView: 'screening',
    geminiConfigured: false,
    geminiKeyMasked: null,
    geminiModel: 'gemini-3.5-flash-lite',
    uploadedImage: null, // { base64, mimeType, dataUrl, name, sizeLabel }
    activeReport: null,
    reports: [],
    agentMode: 'chat',
    agentFeed: []
  };

  const LANG_NAMES = {
    hi: 'Hindi',
    ur: 'Urdu',
    te: 'Telugu',
    ta: 'Tamil',
    bn: 'Bengali',
    mr: 'Marathi',
    gu: 'Gujarati',
    kn: 'Kannada',
    ml: 'Malayalam',
    pa: 'Punjabi',
    en: 'English'
  };

  const SPEECH_LANG_CODES = {
    hi: 'hi-IN',
    ur: 'ur-PK',
    te: 'te-IN',
    ta: 'ta-IN',
    bn: 'bn-IN',
    mr: 'mr-IN',
    gu: 'gu-IN',
    kn: 'kn-IN',
    ml: 'ml-IN',
    pa: 'pa-IN',
    en: 'en-IN'
  };

  const $ = (id) => document.getElementById(id);

  function escapeHtml(str) {
    return String(str ?? '')
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;')
      .replace(/'/g, '&#39;');
  }

  function showToast(message, type = 'info') {
    const container = $('toast-container');
    const el = document.createElement('div');
    el.className = `toast ${type === 'error' ? 'toast-error' : type === 'success' ? 'toast-success' : ''}`;
    el.textContent = message;
    container.appendChild(el);
    setTimeout(() => {
      el.remove();
    }, 4200);
  }

  async function api(path, options = {}) {
    const res = await fetch(path, {
      credentials: 'same-origin',
      headers: {
        'Content-Type': 'application/json',
        ...(options.headers || {})
      },
      ...options
    });
    const data = await res.json().catch(() => ({}));
    if (!res.ok) {
      const err = new Error(data.message || data.error || `Request failed (${res.status})`);
      err.code = data.error;
      err.status = res.status;
      throw err;
    }
    return data;
  }

  // ---------------- AUTH ----------------
  function switchAuthTab(tab) {
    document.querySelectorAll('.auth-tab').forEach((btn) => {
      btn.classList.toggle('active', btn.dataset.authTab === tab);
    });
    $('login-form').classList.toggle('hidden', tab !== 'login');
    $('register-form').classList.toggle('hidden', tab !== 'register');
  }

  function enterApp(user) {
    state.user = user;
    $('auth-view').classList.add('hidden');
    $('app-view').classList.remove('hidden');

    $('user-fullname').textContent = user.full_name;
    $('user-role').textContent = `${user.role} • ${user.location}`;
    $('user-avatar').textContent = (user.full_name || 'N').charAt(0).toUpperCase();

    refreshHealth();
    loadReports();
  }

  function exitApp() {
    state.user = null;
    state.activeReport = null;
    $('app-view').classList.add('hidden');
    $('auth-view').classList.remove('hidden');
    stopSpeaking();
  }

  async function bootstrapAuth() {
    try {
      const data = await api('/api/auth/me', { method: 'GET' });
      if (data.authenticated && data.user) {
        enterApp(data.user);
      }
    } catch {
      // stay on login screen
    }
  }

  $('tab-login-btn').addEventListener('click', () => switchAuthTab('login'));
  $('tab-register-btn').addEventListener('click', () => switchAuthTab('register'));

  $('fill-asha-btn').addEventListener('click', () => {
    $('login-username').value = 'asha';
    $('login-password').value = 'netra2026';
    $('login-form').requestSubmit();
  });

  $('fill-doctor-btn').addEventListener('click', () => {
    $('login-username').value = 'doctor';
    $('login-password').value = 'netra2026';
    $('login-form').requestSubmit();
  });

  $('login-form').addEventListener('submit', async (e) => {
    e.preventDefault();
    const btn = $('login-submit-btn');
    btn.disabled = true;
    try {
      const data = await api('/api/auth/login', {
        method: 'POST',
        body: JSON.stringify({
          username: $('login-username').value.trim(),
          password: $('login-password').value
        })
      });
      showToast(`Welcome, ${data.user.full_name}`, 'success');
      enterApp(data.user);
    } catch (err) {
      showToast(err.message, 'error');
    } finally {
      btn.disabled = false;
    }
  });

  $('register-form').addEventListener('submit', async (e) => {
    e.preventDefault();
    const btn = $('register-submit-btn');
    btn.disabled = true;
    try {
      const data = await api('/api/auth/register', {
        method: 'POST',
        body: JSON.stringify({
          full_name: $('reg-fullname').value.trim(),
          username: $('reg-username').value.trim(),
          role: $('reg-role').value,
          location: $('reg-location').value.trim(),
          password: $('reg-password').value
        })
      });
      showToast('Account created and signed in!', 'success');
      enterApp(data.user);
    } catch (err) {
      showToast(err.message, 'error');
    } finally {
      btn.disabled = false;
    }
  });

  $('logout-btn').addEventListener('click', async () => {
    try {
      await api('/api/auth/logout', { method: 'POST' });
    } catch {
      // ignore
    }
    exitApp();
    showToast('Signed out of NetraAI.');
  });

  // ---------------- NAVIGATION BAR ----------------
  function switchView(viewName) {
    state.activeView = viewName;
    document.querySelectorAll('.nav-btn').forEach((btn) => {
      btn.classList.toggle('active', btn.dataset.view === viewName);
    });
    document.querySelectorAll('.view-section').forEach((sec) => {
      sec.classList.toggle('hidden', sec.id !== `view-${viewName}`);
    });
    if (viewName === 'reports') {
      loadReports();
    }
    if (viewName === 'agent') {
      updateAgentContextHint();
    }
  }

  document.querySelectorAll('.nav-btn').forEach((btn) => {
    btn.addEventListener('click', () => switchView(btn.dataset.view));
  });

  // ---------------- GEMINI API STATUS & KEY MODAL ----------------
  function updateGeminiStatusUI(health) {
    state.geminiConfigured = Boolean(health.gemini_configured);
    state.geminiKeyMasked = health.gemini_key_masked || null;
    state.geminiModel = health.gemini_model || 'gemini-3.5-flash-lite';

    const pill = $('gemini-status-btn');
    const label = $('gemini-status-label');
    if (state.geminiConfigured) {
      pill.classList.remove('status-missing');
      pill.classList.add('status-ready');
      label.textContent = `Gemini Live (${state.geminiModel})`;
      $('gemini-setup-bar').classList.add('hidden');
    } else {
      pill.classList.remove('status-ready');
      pill.classList.add('status-missing');
      label.textContent = 'Connect Gemini Key';
      $('gemini-setup-bar').classList.remove('hidden');
    }

    $('gemini-model-select').value = state.geminiModel;
    $('api-modal-status').innerHTML = state.geminiConfigured
      ? `<strong>Connected:</strong> Key <code>${escapeHtml(state.geminiKeyMasked)}</code> &bull; Model <code>${escapeHtml(state.geminiModel)}</code>`
      : '<strong>Not connected:</strong> Enter your Google Gemini API key below (or set <code>GEMINI_API_KEY</code> in <code>.env</code>).';
  }

  async function refreshHealth() {
    try {
      const health = await api('/api/health', { method: 'GET' });
      updateGeminiStatusUI(health);
    } catch {
      // ignore
    }
  }

  function openApiModal() {
    $('api-test-output').classList.add('hidden');
    $('api-key-modal').classList.remove('hidden');
    refreshHealth();
  }

  function closeApiModal() {
    $('api-key-modal').classList.add('hidden');
  }

  $('gemini-status-btn').addEventListener('click', openApiModal);
  $('close-api-modal').addEventListener('click', closeApiModal);

  $('gemini-setup-bar').addEventListener('submit', async (e) => {
    e.preventDefault();
    const apiKey = $('inline-gemini-key').value.trim();
    if (!apiKey) return;

    const btn = $('inline-connect-btn');
    btn.disabled = true;
    btn.textContent = 'Verifying...';
    try {
      const data = await api('/api/config/gemini-key', {
        method: 'POST',
        body: JSON.stringify({ apiKey, verify: true, saveToEnv: true })
      });
      $('inline-gemini-key').value = '';
      updateGeminiStatusUI(data);
      showToast(`Live Gemini connected (${data.gemini_model})!`, 'success');
    } catch (err) {
      showToast(err.message, 'error');
    } finally {
      btn.disabled = false;
      btn.textContent = 'Connect & Verify';
    }
  });

  $('save-gemini-key-btn').addEventListener('click', async () => {
    const apiKey = $('gemini-key-input').value.trim();
    const model = $('gemini-model-select').value;
    const btn = $('save-gemini-key-btn');
    btn.disabled = true;
    btn.textContent = 'Verifying...';
    try {
      const data = await api('/api/config/gemini-key', {
        method: 'POST',
        body: JSON.stringify({ apiKey: apiKey || undefined, model, verify: Boolean(apiKey), saveToEnv: true })
      });
      $('gemini-key-input').value = '';
      updateGeminiStatusUI(data);
      showToast(`Gemini connected (${data.gemini_model}).`, 'success');
      closeApiModal();
    } catch (err) {
      showToast(err.message, 'error');
    } finally {
      btn.disabled = false;
      btn.textContent = 'Save Key';
    }
  });

  $('clear-gemini-key-btn').addEventListener('click', async () => {
    try {
      const data = await api('/api/config/gemini-key', { method: 'DELETE' });
      updateGeminiStatusUI(data);
      showToast('Reset Gemini key to server environment.');
    } catch (err) {
      showToast(err.message, 'error');
    }
  });

  $('test-gemini-key-btn').addEventListener('click', async () => {
    const out = $('api-test-output');
    out.classList.remove('hidden', 'error');
    out.textContent = 'Testing live connection to Gemini API...';
    try {
      const res = await api('/api/config/test-gemini', { method: 'POST' });
      out.textContent = `Success (${res.model}): ${res.reply}`;
    } catch (err) {
      out.classList.add('error');
      out.textContent = `Error: ${err.message}`;
    }
  });

  // ---------------- WORKFLOW STEP BAR ----------------
  function setWorkflowStep(activeNum) {
    for (let i = 1; i <= 4; i += 1) {
      const el = $(`wf-step-${i}`);
      el.classList.remove('active', 'done');
      if (i < activeNum) el.classList.add('done');
      if (i === activeNum) el.classList.add('active');
    }
  }

  // ---------------- IMAGE UPLOAD & COMPRESSION ----------------
  function processImageFile(file) {
    if (!file || !file.type.startsWith('image/')) {
      showToast('Please select a valid image file (JPG, PNG, WebP).', 'error');
      return;
    }

    const reader = new FileReader();
    reader.onload = () => {
      const img = new Image();
      img.onload = () => {
        // Resize large smartphone photos to max 1280px so mobile uploads are fast & crisp
        const maxDim = 1280;
        let { width, height } = img;
        if (width > maxDim || height > maxDim) {
          const scale = maxDim / Math.max(width, height);
          width = Math.round(width * scale);
          height = Math.round(height * scale);
        }

        const canvas = document.createElement('canvas');
        canvas.width = width;
        canvas.height = height;
        const ctx = canvas.getContext('2d');
        ctx.drawImage(img, 0, 0, width, height);

        const mimeType = file.type === 'image/png' ? 'image/png' : 'image/jpeg';
        const dataUrl = canvas.toDataURL(mimeType, 0.88);
        const base64 = dataUrl.split(',')[1];
        const kb = Math.round((base64.length * 3) / 4 / 1024);

        state.uploadedImage = {
          base64,
          mimeType,
          dataUrl,
          name: file.name,
          sizeLabel: `${width}×${height} • ${kb} KB`
        };

        $('preview-img').src = dataUrl;
        $('preview-meta').textContent = `${file.name} (${state.uploadedImage.sizeLabel})`;
        $('dropzone-empty').classList.add('hidden');
        $('dropzone-preview').classList.remove('hidden');
        setWorkflowStep(1);
      };
      img.src = reader.result;
    };
    reader.readAsDataURL(file);
  }

  function clearUploadedImage() {
    state.uploadedImage = null;
    $('eye-image-input').value = '';
    $('dropzone-preview').classList.add('hidden');
    $('dropzone-empty').classList.remove('hidden');
  }

  const dropzone = $('dropzone');
  $('choose-file-btn').addEventListener('click', (e) => {
    e.stopPropagation();
    $('eye-image-input').click();
  });

  dropzone.addEventListener('click', (e) => {
    if (e.target.closest('button')) return;
    $('eye-image-input').click();
  });

  dropzone.addEventListener('dragover', (e) => {
    e.preventDefault();
    dropzone.classList.add('dragover');
  });

  dropzone.addEventListener('dragleave', () => {
    dropzone.classList.remove('dragover');
  });

  dropzone.addEventListener('drop', (e) => {
    e.preventDefault();
    dropzone.classList.remove('dragover');
    const file = e.dataTransfer.files?.[0];
    if (file) processImageFile(file);
  });

  $('eye-image-input').addEventListener('change', (e) => {
    const file = e.target.files?.[0];
    if (file) processImageFile(file);
  });

  $('clear-image-btn').addEventListener('click', (e) => {
    e.stopPropagation();
    clearUploadedImage();
  });

  $('zoom-preview-btn').addEventListener('click', (e) => {
    e.stopPropagation();
    if (!state.uploadedImage) return;
    $('lightbox-img').src = state.uploadedImage.dataUrl;
    $('lightbox-modal').classList.remove('hidden');
  });

  $('close-lightbox').addEventListener('click', () => {
    $('lightbox-modal').classList.add('hidden');
  });

  // ---------------- SCREENING SUBMISSION & REPORT RENDERING ----------------
  function renderReportCard(report) {
    state.activeReport = report;
    const r = report.result;

    $('result-empty').classList.add('hidden');
    $('result-loading').classList.add('hidden');
    $('result-card').classList.remove('hidden');
    $('report-export-actions').classList.remove('hidden');

    const banner = $('risk-banner');
    banner.className = 'risk-banner';
    const levelLower = (r.riskLevel || 'Moderate').toLowerCase();
    banner.classList.add(`risk-${levelLower}`);

    $('res-risk-level').textContent = (r.riskLevel || 'MODERATE').toUpperCase();
    $('res-image-quality').textContent = `Image: ${r.imageQuality || 'Fair'}`;
    $('res-report-id').textContent = report.id;

    const score = Number(r.riskScore || 50);
    $('res-risk-score-text').textContent = `Risk Score: ${score}/100`;
    const bar = $('res-risk-bar');
    bar.style.width = `${score}%`;
    bar.style.background =
      levelLower === 'urgent' ? 'var(--red)' : levelLower === 'moderate' ? 'var(--amber)' : 'var(--green)';

    $('res-explanation').textContent = r.simpleExplanation || 'No explanation returned.';

    const warnUl = $('res-warning-signs');
    warnUl.innerHTML = '';
    const signs = r.warningSigns?.length ? r.warningSigns : ['No specific warning signs flagged.'];
    signs.forEach((item) => {
      const li = document.createElement('li');
      li.textContent = item;
      warnUl.appendChild(li);
    });

    $('res-voice-lang').textContent = LANG_NAMES[report.language] || 'Hindi';
    const voiceScriptEl = $('res-voice-script');
    voiceScriptEl.textContent = r.patientVoiceScript || '';
    const isRtl = report.language === 'ur';
    voiceScriptEl.dir = isRtl ? 'rtl' : 'ltr';
    voiceScriptEl.classList.toggle('rtl-text', isRtl);
    $('voice-status-note').textContent = '';

    const stepsOl = $('res-next-steps');
    stepsOl.innerHTML = '';
    (r.nextSteps || []).forEach((step) => {
      const li = document.createElement('li');
      li.textContent = step;
      stepsOl.appendChild(li);
    });

    const refBox = $('referral-box');
    refBox.classList.toggle('urgent-referral', levelLower === 'urgent');
    $('res-referral-summary').textContent = r.doctorReferralSummary || '';
    $('res-disclaimer').textContent = r.disclaimer || 'Screening support only, not a medical diagnosis.';

    setWorkflowStep(3);
    updateAgentContextHint();
  }

  $('screening-form').addEventListener('submit', async (e) => {
    e.preventDefault();

    if (!state.uploadedImage) {
      showToast('Please upload or capture an eye photo first.', 'error');
      return;
    }

    const symptoms = Array.from(document.querySelectorAll('#symptoms-group input:checked')).map((el) => el.value);
    const submitBtn = $('run-screen-btn');
    submitBtn.disabled = true;

    setWorkflowStep(2);
    $('result-empty').classList.add('hidden');
    $('result-card').classList.add('hidden');
    $('result-loading').classList.remove('hidden');

    try {
      const data = await api('/api/screen', {
        method: 'POST',
        body: JSON.stringify({
          imageBase64: state.uploadedImage.base64,
          mimeType: state.uploadedImage.mimeType,
          patientName: $('patient-name').value.trim(),
          patientAge: $('patient-age').value.trim(),
          village: $('patient-village').value.trim(),
          diabetesYears: $('diabetes-years').value.trim(),
          bloodSugar: $('blood-sugar').value.trim(),
          language: $('voice-language').value,
          symptoms
        })
      });

      renderReportCard(data.report);
      showToast(`Screening complete: ${data.report.result.riskLevel} risk`, 'success');
      loadReports();
    } catch (err) {
      $('result-loading').classList.add('hidden');
      $('result-empty').classList.remove('hidden');
      setWorkflowStep(1);
      showToast(err.message, 'error');
      if (err.code === 'GEMINI_API_KEY_MISSING') {
        openApiModal();
      }
    } finally {
      submitBtn.disabled = false;
    }
  });

  // ---------------- LIVE VOICE (WEB SPEECH API WITH URDU & REGIONAL FALLBACK) ----------------
  let cachedVoices = [];
  function loadSpeechVoices() {
    if (!('speechSynthesis' in window)) return [];
    cachedVoices = window.speechSynthesis.getVoices() || [];
    return cachedVoices;
  }
  if ('speechSynthesis' in window) {
    loadSpeechVoices();
    window.speechSynthesis.onvoiceschanged = loadSpeechVoices;
  }

  function findVoiceForLang(langPrefix) {
    const voices = cachedVoices.length ? cachedVoices : loadSpeechVoices();
    const lower = langPrefix.toLowerCase();
    return (
      voices.find((v) => v.lang.toLowerCase() === lower) ||
      voices.find((v) => v.lang.toLowerCase().startsWith(lower.split('-')[0]))
    );
  }

  function speakText(text, langCode, fallbackText = '') {
    if (!('speechSynthesis' in window)) {
      showToast('Browser speech synthesis is not supported on this device.', 'error');
      return;
    }
    if (!text && !fallbackText) return;

    const targetBcp = SPEECH_LANG_CODES[langCode] || 'en-IN';
    let chosenVoice = findVoiceForLang(targetBcp);
    if (!chosenVoice && langCode === 'ur') {
      chosenVoice = findVoiceForLang('ur-IN') || findVoiceForLang('ur');
    }

    let textToSpeak = text;
    let speakLang = targetBcp;
    let statusLabel = '';

    // If the browser/OS has no native voice for Urdu/regional language, use speakable fallback cleanly
    if (!chosenVoice && fallbackText) {
      if (langCode === 'ur' || langCode === 'mr') {
        const hiVoice = findVoiceForLang('hi-IN');
        if (hiVoice) {
          chosenVoice = hiVoice;
          speakLang = 'hi-IN';
          textToSpeak = fallbackText;
          statusLabel = `Speaking ${LANG_NAMES[langCode]} via hi-IN phonetic voice`;
        }
      }
      if (!chosenVoice) {
        const enVoice = findVoiceForLang('en-IN') || findVoiceForLang('en-US') || findVoiceForLang('en');
        chosenVoice = enVoice || null;
        speakLang = enVoice ? enVoice.lang : 'en-IN';
        textToSpeak = fallbackText;
        statusLabel = `Speaking ${LANG_NAMES[langCode]} phonetic audio`;
      }
    } else if (chosenVoice) {
      statusLabel = `Speaking ${LANG_NAMES[langCode] || langCode} (${chosenVoice.lang})`;
    }

    const noteEl = $('voice-status-note');
    if (noteEl) noteEl.textContent = statusLabel;

    window.speechSynthesis.cancel();
    if (window.speechSynthesis.paused) {
      window.speechSynthesis.resume();
    }

    const utterance = new SpeechSynthesisUtterance(textToSpeak);
    utterance.lang = speakLang;
    utterance.rate = parseFloat($('voice-rate').value || '0.95');
    if (chosenVoice) utterance.voice = chosenVoice;

    utterance.onerror = () => {
      showToast('Could not play audio on this browser voice. Try another speed or check device volume.', 'error');
    };

    // Short delay avoids Chrome/macOS speechSynthesis cancel-before-speak silence bug
    setTimeout(() => {
      window.speechSynthesis.speak(utterance);
    }, 60);
  }

  function stopSpeaking() {
    if ('speechSynthesis' in window) {
      window.speechSynthesis.cancel();
    }
    const noteEl = $('voice-status-note');
    if (noteEl) noteEl.textContent = '';
  }

  $('play-voice-btn').addEventListener('click', () => {
    if (!state.activeReport) return;
    setWorkflowStep(4);
    speakText(
      state.activeReport.result.patientVoiceScript,
      state.activeReport.language,
      state.activeReport.result.patientVoiceFallback || ''
    );
  });

  $('stop-voice-btn').addEventListener('click', stopSpeaking);

  $('voice-rate').addEventListener('input', (e) => {
    $('voice-rate-val').textContent = `${e.target.value}x`;
  });

  $('copy-referral-btn').addEventListener('click', async () => {
    if (!state.activeReport) return;
    const text = `NetraAI Referral (${state.activeReport.id})\nPatient: ${state.activeReport.patient_name}, Age: ${state.activeReport.patient_age || 'N/A'}\nRisk: ${state.activeReport.result.riskLevel}\nSummary: ${state.activeReport.result.doctorReferralSummary}`;
    await navigator.clipboard.writeText(text).catch(() => {});
    showToast('Doctor referral note copied to clipboard.', 'success');
  });

  $('print-report-btn').addEventListener('click', () => {
    window.print();
  });

  $('send-to-agent-btn').addEventListener('click', () => {
    if (!state.activeReport) return;
    $('include-report-context').checked = true;
    $('agent-prompt').value = `Draft a clear ophthalmology referral letter and patient follow-up instructions for ${state.activeReport.patient_name} (${state.activeReport.result.riskLevel} risk).`;
    switchView('agent');
  });

  // ---------------- GEMINI AGENT & TEXT GENERATOR ----------------
  function updateAgentContextHint() {
    const hint = $('agent-context-hint');
    if (state.activeReport) {
      hint.textContent = `Active: ${state.activeReport.id} — ${state.activeReport.patient_name} (${state.activeReport.result.riskLevel})`;
    } else {
      hint.textContent = 'No active screening report selected yet.';
    }
  }

  document.querySelectorAll('#agent-modes .mode-pill').forEach((pill) => {
    pill.addEventListener('click', () => {
      document.querySelectorAll('#agent-modes .mode-pill').forEach((p) => p.classList.remove('active'));
      pill.classList.add('active');
      state.agentMode = pill.dataset.mode;
    });
  });

  document.querySelectorAll('.prompt-chip').forEach((chip) => {
    chip.addEventListener('click', () => {
      $('agent-prompt').value = chip.dataset.prompt;
    });
  });

  function renderAgentFeed() {
    const feed = $('agent-feed');
    if (!state.agentFeed.length) {
      feed.innerHTML = `
        <div class="result-empty">
          <h3>Gemini Agent Ready</h3>
          <p class="muted">Select a generator mode, choose from 11 languages (Hindi, Urdu, Telugu, Tamil, Bengali, Marathi, Gujarati, Kannada, Malayalam, Punjabi, English), and submit a prompt to generate live clinical text.</p>
        </div>
      `;
      return;
    }

    feed.innerHTML = '';
    state.agentFeed.forEach((entry) => {
      const card = document.createElement('div');
      card.className = 'agent-entry';

      const head = document.createElement('div');
      head.className = 'agent-entry-head';
      head.innerHTML = `
        <div>
          <span class="badge badge-status">${entry.mode.replace('_', ' ')}</span>
          <span class="badge badge-low">${LANG_NAMES[entry.language] || entry.language}</span>
          <small class="muted">${entry.model}</small>
        </div>
        <div class="preview-actions">
          <button type="button" class="btn btn-outline btn-xs js-speak-entry">Speak</button>
          <button type="button" class="btn btn-outline btn-xs js-copy-entry">Copy</button>
        </div>
      `;

      const q = document.createElement('div');
      q.className = 'agent-user-q';
      q.textContent = entry.prompt;

      const out = document.createElement('pre');
      out.className = 'agent-output-text';
      if (entry.language === 'ur') {
        out.dir = 'rtl';
        out.classList.add('rtl-text');
      }
      out.textContent = entry.text;

      head.querySelector('.js-speak-entry').addEventListener('click', () => {
        speakText(entry.text, entry.language, entry.speakableFallback || '');
      });
      head.querySelector('.js-copy-entry').addEventListener('click', async () => {
        await navigator.clipboard.writeText(entry.text).catch(() => {});
        showToast('Generated text copied.', 'success');
      });

      card.appendChild(head);
      card.appendChild(q);
      card.appendChild(out);
      feed.appendChild(card);
    });
  }

  $('agent-form').addEventListener('submit', async (e) => {
    e.preventDefault();
    const prompt = $('agent-prompt').value.trim();
    if (!prompt) return;

    const btn = $('agent-submit-btn');
    btn.disabled = true;
    btn.textContent = 'Generating with Gemini...';

    let reportContext = '';
    if ($('include-report-context').checked && state.activeReport) {
      const r = state.activeReport;
      reportContext = `Report ID: ${r.id}\nPatient: ${r.patient_name}, Age: ${r.patient_age}\nVillage: ${r.village}\nDiabetes Years: ${r.diabetes_years}\nRisk Level: ${r.result.riskLevel}\nWarning Signs: ${r.result.warningSigns.join('; ')}\nReferral Summary: ${r.result.doctorReferralSummary}`;
    }

    try {
      const data = await api('/api/agent/generate', {
        method: 'POST',
        body: JSON.stringify({
          prompt,
          mode: state.agentMode,
          language: $('agent-language').value,
          reportContext
        })
      });

      state.agentFeed.unshift({
        prompt,
        mode: data.mode,
        language: data.language,
        model: data.model,
        text: data.text,
        speakableFallback: data.speakableFallback || ''
      });
      renderAgentFeed();
      showToast('Gemini text generated.', 'success');
    } catch (err) {
      showToast(err.message, 'error');
      if (err.code === 'GEMINI_API_KEY_MISSING') {
        openApiModal();
      }
    } finally {
      btn.disabled = false;
      btn.textContent = 'Generate with Gemini Agent';
    }
  });

  $('clear-agent-feed-btn').addEventListener('click', () => {
    state.agentFeed = [];
    renderAgentFeed();
  });

  // ---------------- REPORTS & HISTORY ----------------
  async function loadReports() {
    if (!state.user) return;
    try {
      const data = await api('/api/reports', { method: 'GET' });
      state.reports = data.reports || [];
      const stats = data.stats || { total: 0, low: 0, moderate: 0, urgent: 0 };

      $('nav-report-count').textContent = stats.total;
      $('kpi-total').textContent = stats.total;
      $('kpi-low').textContent = stats.low;
      $('kpi-moderate').textContent = stats.moderate;
      $('kpi-urgent').textContent = stats.urgent;

      renderReportsList();
    } catch {
      // ignore if logged out
    }
  }

  function renderReportsList() {
    const list = $('reports-list');
    const query = $('reports-search').value.trim().toLowerCase();
    const filter = $('reports-filter').value;

    const filtered = state.reports.filter((rep) => {
      const risk = rep.result?.riskLevel || '';
      if (filter !== 'ALL' && risk !== filter) return false;
      if (!query) return true;
      return (
        (rep.patient_name || '').toLowerCase().includes(query) ||
        (rep.village || '').toLowerCase().includes(query) ||
        (rep.id || '').toLowerCase().includes(query)
      );
    });

    if (!filtered.length) {
      list.innerHTML = `<div class="result-empty"><p class="muted">No matching screening reports found.</p></div>`;
      return;
    }

    list.innerHTML = '';
    filtered.forEach((rep) => {
      const risk = rep.result?.riskLevel || 'Moderate';
      const badgeCls = risk === 'Urgent' ? 'badge-urgent' : risk === 'Moderate' ? 'badge-moderate' : 'badge-low';

      const row = document.createElement('div');
      row.className = 'report-row';

      const img = document.createElement('img');
      img.className = 'report-thumb';
      img.src = rep.image_preview || '';
      img.alt = rep.patient_name;

      const info = document.createElement('div');
      info.innerHTML = `
        <div class="report-row-top">
          <strong>${escapeHtml(rep.patient_name)}</strong>
          <span class="badge ${badgeCls}">${escapeHtml(risk)}</span>
          <span class="badge badge-status">${escapeHtml(rep.status)}</span>
          <small class="muted">${escapeHtml(rep.id)}</small>
        </div>
        <div class="muted">
          Age: ${escapeHtml(rep.patient_age || 'N/A')} &bull; Village: ${escapeHtml(rep.village)} &bull; Diabetes: ${escapeHtml(rep.diabetes_years || 'N/A')} yrs &bull; Screened by ${escapeHtml(rep.screened_by)}
        </div>
        <div style="margin-top:4px;font-size:0.86rem;">${escapeHtml(rep.result?.doctorReferralSummary || '')}</div>
        ${rep.doctor_notes ? `<div style="margin-top:4px;font-size:0.84rem;color:var(--teal);"><strong>Doctor Note:</strong> ${escapeHtml(rep.doctor_notes)}</div>` : ''}
      `;

      const actions = document.createElement('div');
      actions.className = 'report-row-actions';

      const viewBtn = document.createElement('button');
      viewBtn.className = 'btn btn-primary btn-xs';
      viewBtn.textContent = 'Open Report';
      viewBtn.addEventListener('click', () => {
        renderReportCard(rep);
        switchView('screening');
      });

      const reviewBtn = document.createElement('button');
      reviewBtn.className = 'btn btn-outline btn-xs';
      reviewBtn.textContent = 'Doctor Review';
      reviewBtn.addEventListener('click', async () => {
        const note = window.prompt('Enter doctor review / follow-up note:', rep.doctor_notes || 'Referred to district eye clinic.');
        if (note === null) return;
        try {
          await api(`/api/reports/${encodeURIComponent(rep.id)}`, {
            method: 'PATCH',
            body: JSON.stringify({ status: 'Doctor Reviewed', doctor_notes: note })
          });
          showToast('Report updated with doctor review.', 'success');
          loadReports();
        } catch (err) {
          showToast(err.message, 'error');
        }
      });

      actions.appendChild(viewBtn);
      actions.appendChild(reviewBtn);

      row.appendChild(img);
      row.appendChild(info);
      row.appendChild(actions);
      list.appendChild(row);
    });
  }

  $('reports-search').addEventListener('input', renderReportsList);
  $('reports-filter').addEventListener('change', renderReportsList);
  $('refresh-reports-btn').addEventListener('click', loadReports);

  // Init
  bootstrapAuth();
})();
