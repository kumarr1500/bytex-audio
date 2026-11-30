const pako = require('pako');

const audioSelect = document.getElementById('audioDevice');
const micOutputSelect = document.getElementById('micOutputDevice');
const codeInput = document.getElementById('codeInput');
const connectBtn = document.getElementById('connectBtn');
const disconnectAllBtn = document.getElementById('disconnectAllBtn');
const autoReconnectChk = document.getElementById('autoReconnectChk');
const savedChipsEl = document.getElementById('savedChips');
const statusEl = document.getElementById('status');
const deviceListEl = document.getElementById('deviceList');

const SAVED_CODES_KEY = 'pcspeaker_saved_codes';
const AUTO_CONNECT_KEY = 'pcspeaker_auto_connect';

let localStream = null;
const peers = new Map();

function setStatus(text) {
  statusEl.textContent = text;
}

function getSavedCodes() {
  try {
    return JSON.parse(localStorage.getItem(SAVED_CODES_KEY) || '[]');
  } catch {
    return [];
  }
}

function saveCode(code) {
  const list = getSavedCodes();
  if (!list.includes(code)) {
    list.push(code);
    localStorage.setItem(SAVED_CODES_KEY, JSON.stringify(list));
    renderSavedChips();
  }
}

function removeSavedCode(code) {
  const list = getSavedCodes().filter((c) => c !== code);
  localStorage.setItem(SAVED_CODES_KEY, JSON.stringify(list));
  renderSavedChips();
}

function renderSavedChips() {
  const list = getSavedCodes();
  savedChipsEl.innerHTML = '';
  list.forEach((code) => {
    const chip = document.createElement('div');
    chip.className = 'chip';

    const label = document.createElement('span');
    label.className = 'chip-connect';
    label.textContent = `⚡ ${code.slice(0, 3)} ${code.slice(3)}`;
    label.title = 'Click karke turant connect karein';
    label.onclick = () => addDevice(code);

    const del = document.createElement('span');
    del.className = 'chip-del';
    del.textContent = '×';
    del.title = 'Saved list se hatayein';
    del.onclick = () => removeSavedCode(code);

    chip.appendChild(label);
    chip.appendChild(del);
    savedChipsEl.appendChild(chip);
  });
}

function compressSdp(sdp) {
  const deflated = pako.deflate(sdp);
  let binary = '';
  for (let i = 0; i < deflated.length; i++) {
    binary += String.fromCharCode(deflated[i]);
  }
  return btoa(binary);
}

function decompressSdp(b64) {
  const binary = atob(b64.trim());
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) {
    bytes[i] = binary.charCodeAt(i);
  }
  return pako.inflate(bytes, { to: 'string' });
}

function optimizeOpusSdp(sdp) {
  const lines = sdp.split('\r\n');
  let opusPayload = null;
  for (const line of lines) {
    const match = line.match(/^a=rtpmap:(\d+) opus\/48000\/2/i);
    if (match) {
      opusPayload = match[1];
      break;
    }
  }
  if (!opusPayload) return sdp;

  const updated = [];
  for (const line of lines) {
    if (line.startsWith(`a=fmtp:${opusPayload} `)) {
      updated.push(
        `${line};stereo=1;sprop-stereo=1;maxaveragebitrate=256000;minptime=10;useinbandfec=0;usedtx=0;cbr=1`
      );
      updated.push('a=ptime:10');
      updated.push('a=maxptime:10');
    } else if (line.startsWith('a=ptime:') || line.startsWith('a=maxptime:')) {
      continue;
    } else {
      updated.push(line);
    }
  }
  return updated.join('\r\n');
}

async function loadAudioDevices() {
  try {
    const tempStream = await navigator.mediaDevices.getUserMedia({ audio: true });
    tempStream.getTracks().forEach((t) => t.stop());

    const devices = await navigator.mediaDevices.enumerateDevices();
    const inputs = devices.filter((d) => d.kind === 'audioinput');
    const outputs = devices.filter((d) => d.kind === 'audiooutput');

    audioSelect.innerHTML = '';
    inputs.forEach((device) => {
      const opt = document.createElement('option');
      opt.value = device.deviceId;
      opt.textContent = device.label || `Audio Input ${audioSelect.length + 1}`;
      if (opt.textContent.toLowerCase().includes('cable output')) {
        opt.selected = true;
      }
      audioSelect.appendChild(opt);
    });

    micOutputSelect.innerHTML = '';
    const muteOpt = document.createElement('option');
    muteOpt.value = 'none';
    muteOpt.textContent = 'Disabled (Reverse Mic Off)';
    micOutputSelect.appendChild(muteOpt);

    outputs.forEach((device) => {
      // CABLE Input ko avoid karein warna feedback loop ban sakta hai
      if (device.label.toLowerCase().includes('cable input')) return;
      const opt = document.createElement('option');
      opt.value = device.deviceId;
      opt.textContent = device.label || `Audio Output ${micOutputSelect.length}`;
      micOutputSelect.appendChild(opt);
    });
  } catch (err) {
    setStatus('Audio devices load nahi ho sake: ' + err.message);
  }
}

async function applyMicOutputToAll() {
  const targetSink = micOutputSelect.value;
  for (const entry of peers.values()) {
    if (!entry.remoteAudio) continue;
    if (targetSink === 'none') {
      entry.remoteAudio.muted = true;
    } else {
      entry.remoteAudio.muted = false;
      if (typeof entry.remoteAudio.setSinkId === 'function') {
        try {
          await entry.remoteAudio.setSinkId(targetSink);
        } catch {}
      }
    }
  }
}

async function ensureLocalStream() {
  if (localStream) return localStream;

  localStream = await navigator.mediaDevices.getUserMedia({
    audio: {
      deviceId: audioSelect.value ? { exact: audioSelect.value } : undefined,
      echoCancellation: false,
      noiseSuppression: false,
      autoGainControl: false,
      channelCount: 2,
      sampleRate: 48000,
      latency: 0,
    },
    video: false,
  });

  audioSelect.disabled = true;
  return localStream;
}

function stopLocalStreamIfUnused() {
  if (peers.size === 0 && localStream) {
    localStream.getTracks().forEach((t) => t.stop());
    localStream = null;
    audioSelect.disabled = false;
  }
}

function waitForIceGathering(peer) {
  return new Promise((resolve) => {
    if (peer.iceGatheringState === 'complete') return resolve();
    const timer = setTimeout(resolve, 3000);
    peer.onicegatheringstatechange = () => {
      if (peer.iceGatheringState === 'complete') {
        clearTimeout(timer);
        resolve();
      }
    };
  });
}

function renderDeviceList() {
  deviceListEl.innerHTML = '';

  let connectedCount = 0;
  peers.forEach((entry, code) => {
    if (entry.isConnected) connectedCount++;

    const card = document.createElement('div');
    card.className = `device-card ${entry.isConnected ? 'connected' : ''}`;

    const info = document.createElement('div');
    info.className = 'device-info';

    const codeLabel = document.createElement('span');
    codeLabel.className = 'device-code';
    codeLabel.textContent = `Phone ${code.slice(0, 3)} ${code.slice(3)}`;

    const stateLabel = document.createElement('span');
    stateLabel.className = 'device-state';
    stateLabel.textContent = entry.stateText;

    info.appendChild(codeLabel);
    info.appendChild(stateLabel);

    const removeBtn = document.createElement('button');
    removeBtn.className = 'remove-btn';
    removeBtn.textContent = 'Disconnect';
    removeBtn.onclick = () => disconnectDevice(code);

    card.appendChild(info);
    card.appendChild(removeBtn);
    deviceListEl.appendChild(card);
  });

  disconnectAllBtn.style.display = peers.size > 0 ? 'block' : 'none';

  if (peers.size === 0) {
    setStatus('Ready. Saved PIN par click karein ya naya code daalein.');
  } else {
    setStatus(`${connectedCount} / ${peers.size} device(s) connected.`);
  }
}

function disconnectDevice(code) {
  const entry = peers.get(code);
  if (!entry) return;

  if (entry.answerSource) entry.answerSource.close();
  if (entry.remoteAudio) {
    entry.remoteAudio.pause();
    entry.remoteAudio.srcObject = null;
  }
  if (entry.pc) entry.pc.close();

  peers.delete(code);
  stopLocalStreamIfUnused();
  renderDeviceList();
}

function disconnectAll() {
  Array.from(peers.keys()).forEach((code) => disconnectDevice(code));
}

async function addDevice(code) {
  if (!/^\d{6}$/.test(code)) {
    setStatus('Kripya sahi 6-digit PIN daalein.');
    return;
  }
  if (peers.has(code)) {
    setStatus(`Phone ${code} pehle se list mein hai.`);
    return;
  }

  codeInput.value = '';
  saveCode(code);

  const entry = {
    code,
    pc: null,
    answerSource: null,
    remoteAudio: null,
    isConnected: false,
    stateText: 'Offer ban raha hai...',
  };
  peers.set(code, entry);
  renderDeviceList();

  try {
    const stream = await ensureLocalStream();

    const pc = new RTCPeerConnection({
      iceServers: [{ urls: 'stun:stun.l.google.com:19302' }],
    });
    entry.pc = pc;
    // On-Demand Reverse Mic ke liye P2P control channel
    const dc = pc.createDataChannel('control');
    dc.onmessage = async (event) => {
      try {
        const msg = JSON.parse(event.data);
        if (msg.type === 'offer' && msg.sdp) {
          await pc.setRemoteDescription({ type: 'offer', sdp: msg.sdp });
          const ans = await pc.createAnswer();
          ans.sdp = optimizeOpusSdp(ans.sdp);
          await pc.setLocalDescription(ans);
          dc.send(JSON.stringify({ type: 'answer', sdp: ans.sdp }));
        }
      } catch (e) {
        console.error('Mic renegotiation error:', e);
      }
    };

    stream.getTracks().forEach((track) => pc.addTrack(track, stream));

    // Phone se aane wale Reverse Mic audio ko receive karein
    pc.ontrack = async (event) => {
      if (event.track.kind !== 'audio') return;
      const audioEl = new Audio();
      audioEl.srcObject = event.streams[0] || new MediaStream([event.track]);
      audioEl.autoplay = true;
      entry.remoteAudio = audioEl;

      const targetSink = micOutputSelect.value;
      if (targetSink === 'none') {
        audioEl.muted = true;
      } else if (typeof audioEl.setSinkId === 'function') {
        try {
          await audioEl.setSinkId(targetSink);
        } catch {}
      }
      audioEl.play().catch(() => {});
    };

    pc.onconnectionstatechange = () => {
      if (!peers.has(code)) return;
      if (pc.connectionState === 'connected') {
        entry.isConnected = true;
        entry.stateText = 'Connected (Speaker + Reverse Mic Ready)';
        renderDeviceList();
      } else if (
        pc.connectionState === 'disconnected' ||
        pc.connectionState === 'failed' ||
        pc.connectionState === 'closed'
      ) {
        disconnectDevice(code);
      }
    };

    const offer = await pc.createOffer();
    offer.sdp = optimizeOpusSdp(offer.sdp);
    await pc.setLocalDescription(offer);
    await waitForIceGathering(pc);

    const compressedOffer = compressSdp(pc.localDescription.sdp);
    const offerTopic = `pcspeaker-v1-${code}-offer`;
    const answerTopic = `pcspeaker-v1-${code}-answer`;

    entry.stateText = 'Phone ka wait ho raha hai...';
    renderDeviceList();

    const answerSource = new EventSource(`https://ntfy.sh/${answerTopic}/sse`);
    entry.answerSource = answerSource;

    answerSource.onmessage = async (event) => {
      try {
        const payload = JSON.parse(event.data);
        if (payload.event === 'message' && payload.message) {
          answerSource.close();
          entry.answerSource = null;
          entry.stateText = 'Answer mila, P2P connect ho raha hai...';
          renderDeviceList();

          const answerSdp = decompressSdp(payload.message);
          await pc.setRemoteDescription({ type: 'answer', sdp: answerSdp });
        }
      } catch (e) {
        entry.stateText = 'Answer error: ' + e.message;
        renderDeviceList();
      }
    };

    const res = await fetch(`https://ntfy.sh/${offerTopic}`, {
      method: 'POST',
      body: compressedOffer,
    });

    if (!res.ok) {
      throw new Error('Relay error (' + res.status + ')');
    }
  } catch (err) {
    setStatus(`Device ${code} error: ` + err.message);
    disconnectDevice(code);
  }
}

connectBtn.onclick = () => addDevice(codeInput.value.trim());
disconnectAllBtn.onclick = disconnectAll;
micOutputSelect.onchange = applyMicOutputToAll;

autoReconnectChk.checked = localStorage.getItem(AUTO_CONNECT_KEY) === 'true';
autoReconnectChk.onchange = () => {
  localStorage.setItem(AUTO_CONNECT_KEY, String(autoReconnectChk.checked));
};

codeInput.addEventListener('input', () => {
  codeInput.value = codeInput.value.replace(/\D/g, '').slice(0, 6);
});

codeInput.addEventListener('keydown', (e) => {
  if (e.key === 'Enter') addDevice(codeInput.value.trim());
});

(async () => {
  renderSavedChips();
  await loadAudioDevices();

  // Startup par Auto-Reconnect agar checkbox tick hai
  if (autoReconnectChk.checked) {
    const saved = getSavedCodes();
    for (const code of saved) {
      addDevice(code);
    }
  }
})();