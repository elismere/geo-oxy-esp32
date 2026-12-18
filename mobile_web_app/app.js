// Geo-to-Oxy ESP32 BLE Mobile Web App
'use strict';

const BLE_SERVICE_UUID = '6e400001-b5a3-f393-e0a9-e50e24dcca9e';
const BLE_RX_CHAR_UUID = '6e400002-b5a3-f393-e0a9-e50e24dcca9e';
const BLE_TX_CHAR_UUID = '6e400003-b5a3-f393-e0a9-e50e24dcca9e';
const BLE_DEVICE_NAME = 'ESP32-RC-Receiver';

const WGS84_A = 6378137.0;
const WGS84_F = 1.0 / 298.257223563;
const WGS84_E2 = 2.0 * WGS84_F - WGS84_F * WGS84_F;
const EARTH_MEAN_RADIUS = 6371000.0;

const degToRad = (deg) => (deg * Math.PI) / 180.0;
const radToDeg = (rad) => (rad * 180.0) / Math.PI;

function radiiAtLat(latRad, model) {
  if (model === 'spherical') {
    return { rM: EARTH_MEAN_RADIUS, rN: EARTH_MEAN_RADIUS };
  }
  const sinPhi = Math.sin(latRad);
  const denom = Math.sqrt(1.0 - WGS84_E2 * sinPhi * sinPhi);
  const rM = (WGS84_A * (1.0 - WGS84_E2)) / (denom * denom * denom);
  const rN = WGS84_A / denom;
  return { rM, rN };
}

function haversineDistance(p1, p2) {
  const phi1 = degToRad(p1.lat);
  const phi2 = degToRad(p2.lat);
  const dPhi = degToRad(p2.lat - p1.lat);
  const dLambda = degToRad(p2.lng - p1.lng);
  const a =
    Math.sin(dPhi / 2) ** 2 +
    Math.cos(phi1) * Math.cos(phi2) * Math.sin(dLambda / 2) ** 2;
  return 2 * EARTH_MEAN_RADIUS * Math.atan2(Math.sqrt(a), Math.sqrt(1 - a));
}

function geotagToOxy(origin, target, model = 'wgs84') {
  const phiM = degToRad((origin.lat + target.lat) * 0.5);
  const { rM, rN } = radiiAtLat(phiM, model);
  const dPhi = degToRad(target.lat - origin.lat);
  const dLambda = degToRad(target.lng - origin.lng);

  const x = dLambda * rN * Math.cos(phiM);
  const y = dPhi * rM;
  const planarDistance = Math.hypot(x, y);
  const geodesicDistance = haversineDistance(origin, target);

  let bearing = radToDeg(Math.atan2(x, y));
  if (bearing < 0) bearing += 360.0;
  if (bearing >= 360.0) bearing -= 360.0;

  const cartesianAngle = radToDeg(Math.atan2(y, x));
  return { x, y, planarDistance, geodesicDistance, bearing, cartesianAngle };
}

function oxyToGeotag(origin, xMeters, yMeters, model = 'wgs84') {
  let phiM = degToRad(origin.lat);
  let lat2 = origin.lat;
  let lng2 = origin.lng;
  for (let i = 0; i < 2; i++) {
    const { rM, rN } = radiiAtLat(phiM, model);
    lat2 = origin.lat + radToDeg(yMeters / rM);
    const cosPhiM = Math.abs(Math.cos(phiM)) < 1e-9 ? 1e-9 : Math.cos(phiM);
    lng2 = origin.lng + radToDeg(xMeters / (rN * cosPhiM));
    phiM = degToRad((origin.lat + lat2) * 0.5);
  }
  return { lat: lat2, lng: lng2 };
}

// App State
const state = {
  p1: { lat: 10.762622, lng: 106.660172 },
  p2: { lat: 10.76345, lng: 106.66121 },
  activePin: 'p2',
  model: 'wgs84',
  format: 'csv',
  autoSend: false,
  autoStart: true,
  simMode: false,
  googleApiKey: localStorage.getItem('geo_oxy_gmaps_key') || '',
  bleDevice: null,
  bleRxChar: null,
  bleTxChar: null,
  txNotifyBuffer: '',
  txOxyPending: null,
  bleWriteQueue: Promise.resolve(),
  stmHasLogs: false,
  l2LastStatus: 'STATE:MANUAL',
  autoCaptureOn: false,
  simHwTimer: null,
  hw: newHwState(),
};

const HW_STALE_MS = 2500;

function newHwState() {
  return {
    received: false,
    lastHwMs: 0,
    lastStmMs: 0,
    rdy: false,
    imu: false,
    cal: false,
    mag: false,
    tof: false,
    npu: false,
    lcd: false,
    hdg: null,
    d: 65535,
    cap: false,
  };
}

// DOM References
const el = {
  bleStatusDot: document.getElementById('bleStatusDot'),
  layerSelect: document.getElementById('layerSelect'),
  searchInput: document.getElementById('searchInput'),
  btnSearch: document.getElementById('btnSearch'),
  btnGps: document.getElementById('btnGps'),
  btnSwap: document.getElementById('btnSwap'),
  btnModeP1: document.getElementById('btnModeP1'),
  btnModeP2: document.getElementById('btnModeP2'),
  btnFrame: document.getElementById('btnFrame'),
  badgeP1: document.getElementById('badgeP1'),
  badgeP2: document.getElementById('badgeP2'),
  inputX: document.getElementById('inputX'),
  inputY: document.getElementById('inputY'),
  valDistance: document.getElementById('valDistance'),
  valAngles: document.getElementById('valAngles'),
  geodesicMeta: document.getElementById('geodesicMeta'),
  projectionSelect: document.getElementById('projectionSelect'),
  btnQuickSend: document.getElementById('btnQuickSend'),
  oxyCanvas: document.getElementById('oxyCanvas'),
  btnBleConnect: document.getElementById('btnBleConnect'),
  btnBleDisconnect: document.getElementById('btnBleDisconnect'),
  btnBleSend: document.getElementById('btnBleSend'),
  chkSimMode: document.getElementById('chkSimMode'),
  chkAutoStart: document.getElementById('chkAutoStart'),
  chkAutoSend: document.getElementById('chkAutoSend'),
  formatSelect: document.getElementById('formatSelect'),
  payloadPreview: document.getElementById('payloadPreview'),
  bleLog: document.getElementById('bleLog'),
  apiKeyModal: document.getElementById('apiKeyModal'),
  btnApiKey: document.getElementById('btnApiKey'),
  btnCloseModal: document.getElementById('btnCloseModal'),
  btnSaveApiKey: document.getElementById('btnSaveApiKey'),
  googleApiKeyInput: document.getElementById('googleApiKeyInput'),
  btnInstallApp: document.getElementById('btnInstallApp'),
  installModal: document.getElementById('installModal'),
  btnCloseInstallModal: document.getElementById('btnCloseInstallModal'),
  btnTriggerInstall: document.getElementById('btnTriggerInstall'),
  secureOriginAlert: document.getElementById('secureOriginAlert'),
  txtOriginUrl: document.getElementById('txtOriginUrl'),
  btnCopyOrigin: document.getElementById('btnCopyOrigin'),
  btnCopyFlag: document.getElementById('btnCopyFlag'),
  btnRcStop: document.getElementById('btnRcStop'),
  btnRcAuto: document.getElementById('btnRcAuto'),
  btnAutoCapture: document.getElementById('btnAutoCapture'),
  btnStmReset: document.getElementById('btnStmReset'),
  btnClearStm: document.getElementById('btnClearStm'),
  btnRcSendOxy: document.getElementById('btnRcSendOxy'),
  l2StatusBanner: document.getElementById('l2StatusBanner'),
  stmTelemetryLog: document.getElementById('stmTelemetryLog'),
  hwSummaryBadge: document.getElementById('hwSummaryBadge'),
  hwQuickMeta: document.getElementById('hwQuickMeta'),
  chipBle: document.getElementById('chipBle'),
  chipStm: document.getElementById('chipStm'),
  chipImu: document.getElementById('chipImu'),
  chipMag: document.getElementById('chipMag'),
  chipTof: document.getElementById('chipTof'),
  chipNpu: document.getElementById('chipNpu'),
  chipLcd: document.getElementById('chipLcd'),
};

function logBle(msg) {
  const now = new Date().toTimeString().slice(0, 8);
  const line = document.createElement('div');
  line.textContent = `[${now}] ${msg}`;
  el.bleLog.prepend(line);
  while (el.bleLog.children.length > 60) {
    el.bleLog.removeChild(el.bleLog.lastChild);
  }
}

// Initialize Leaflet Map with Google Maps & OSM Layers
const tileLayers = {
  googleRoadmap: L.tileLayer('https://mt1.google.com/vt/lyrs=m&x={x}&y={y}&z={z}', {
    maxZoom: 21,
    attribution: 'Google Maps',
  }),
  googleHybrid: L.tileLayer('https://mt1.google.com/vt/lyrs=y&x={x}&y={y}&z={z}', {
    maxZoom: 21,
    attribution: 'Google Hybrid',
  }),
  googleSatellite: L.tileLayer('https://mt1.google.com/vt/lyrs=s&x={x}&y={y}&z={z}', {
    maxZoom: 21,
    attribution: 'Google Satellite',
  }),
  googleTerrain: L.tileLayer('https://mt1.google.com/vt/lyrs=p&x={x}&y={y}&z={z}', {
    maxZoom: 20,
    attribution: 'Google Terrain',
  }),
  osm: L.tileLayer('https://tile.openstreetmap.org/{z}/{x}/{y}.png', {
    maxZoom: 19,
    attribution: '© OpenStreetMap',
  }),
};

const map = L.map('map', {
  center: [state.p1.lat, state.p1.lng],
  zoom: 17,
  layers: [tileLayers.googleRoadmap],
});

let currentTileLayer = tileLayers.googleRoadmap;

const makeIcon = (label, cls) =>
  L.divIcon({
    className: '',
    html: `<div class="pin-pill ${cls}">${label}</div>`,
    iconSize: [74, 24],
    iconAnchor: [37, 12],
  });

const markerP1 = L.marker([state.p1.lat, state.p1.lng], {
  draggable: true,
  icon: makeIcon('P1 O(0,0)', 'pin-p1'),
}).addTo(map);

const markerP2 = L.marker([state.p2.lat, state.p2.lng], {
  draggable: true,
  icon: makeIcon('P2 Target', 'pin-p2'),
}).addTo(map);

const vectorLine = L.polyline(
  [
    [state.p1.lat, state.p1.lng],
    [state.p2.lat, state.p2.lng],
  ],
  { color: '#22d3ee', weight: 3, dashArray: '6 4' }
).addTo(map);

function buildPayload(oxy) {
  if (state.format === 'json') {
    return JSON.stringify({
      x: Number(oxy.x.toFixed(3)),
      y: Number(oxy.y.toFixed(3)),
      d: Number(oxy.planarDistance.toFixed(3)),
      brg: Number(oxy.bearing.toFixed(2)),
      lat1: Number(state.p1.lat.toFixed(6)),
      lng1: Number(state.p1.lng.toFixed(6)),
      lat2: Number(state.p2.lat.toFixed(6)),
      lng2: Number(state.p2.lng.toFixed(6)),
    });
  }
  return (
    `OXY,${oxy.x.toFixed(3)},${oxy.y.toFixed(3)},${oxy.planarDistance.toFixed(3)},` +
    `${oxy.bearing.toFixed(2)},${state.p1.lat.toFixed(6)},${state.p1.lng.toFixed(6)},` +
    `${state.p2.lat.toFixed(6)},${state.p2.lng.toFixed(6)}\n`
  );
}

function drawOxyPlane(x, y) {
  const canvas = el.oxyCanvas;
  const ctx = canvas.getContext('2d');
  const w = canvas.width;
  const h = canvas.height;
  const cx = w / 2;
  const cy = h / 2;
  const pad = 22;
  const span = Math.min(w, h) / 2 - pad;

  ctx.clearRect(0, 0, w, h);
  ctx.fillStyle = '#020617';
  ctx.fillRect(0, 0, w, h);

  const maxCoord = Math.max(Math.abs(x), Math.abs(y));
  const scaleMeters = maxCoord < 1e-3 ? 10.0 : maxCoord * 1.3;
  const pxPerMeter = span / scaleMeters;

  // Grid
  ctx.strokeStyle = 'rgba(255,255,255,0.08)';
  ctx.lineWidth = 1;
  for (let i = -4; i <= 4; i++) {
    const d = (i / 4) * span;
    ctx.beginPath();
    ctx.moveTo(cx + d, cy - span);
    ctx.lineTo(cx + d, cy + span);
    ctx.stroke();

    ctx.beginPath();
    ctx.moveTo(cx - span, cy + d);
    ctx.lineTo(cx + span, cy + d);
    ctx.stroke();
  }

  // Axes
  ctx.strokeStyle = 'rgba(255,255,255,0.45)';
  ctx.lineWidth = 1.4;
  ctx.beginPath();
  ctx.moveTo(cx - span, cy);
  ctx.lineTo(cx + span, cy);
  ctx.moveTo(cx, cy - span);
  ctx.lineTo(cx, cy + span);
  ctx.stroke();

  ctx.fillStyle = '#94a3b8';
  ctx.font = 'bold 11px sans-serif';
  ctx.fillText('+X(E)', cx + span - 30, cy + 12);
  ctx.fillText('+Y(N)', cx + 5, cy - span + 10);

  const px = cx + x * pxPerMeter;
  const py = cy - y * pxPerMeter;

  // Projections
  ctx.save();
  ctx.setLineDash([4, 4]);
  ctx.strokeStyle = 'rgba(56,189,248,0.65)';
  ctx.beginPath();
  ctx.moveTo(px, py);
  ctx.lineTo(px, cy);
  ctx.moveTo(px, py);
  ctx.lineTo(cx, py);
  ctx.stroke();
  ctx.restore();

  // Vector OP
  ctx.strokeStyle = '#22d3ee';
  ctx.lineWidth = 2.5;
  ctx.beginPath();
  ctx.moveTo(cx, cy);
  ctx.lineTo(px, py);
  ctx.stroke();

  // Origin O(0,0)
  ctx.fillStyle = '#10b981';
  ctx.beginPath();
  ctx.arc(cx, cy, 5, 0, Math.PI * 2);
  ctx.fill();

  // Target P(x,y)
  ctx.fillStyle = '#f43f5e';
  ctx.beginPath();
  ctx.arc(px, py, 6, 0, Math.PI * 2);
  ctx.fill();

  ctx.fillStyle = '#fda4af';
  ctx.font = 'bold 11px monospace';
  const lbl = `P(${x.toFixed(1)}, ${y.toFixed(1)})`;
  ctx.fillText(lbl, Math.min(Math.max(px + 6, 6), w - 108), Math.min(Math.max(py - 8, 14), h - 8));
}

function refreshUi({ skipInputUpdate = false, triggerAutoSend = false } = {}) {
  markerP1.setLatLng([state.p1.lat, state.p1.lng]);
  markerP2.setLatLng([state.p2.lat, state.p2.lng]);
  vectorLine.setLatLngs([
    [state.p1.lat, state.p1.lng],
    [state.p2.lat, state.p2.lng],
  ]);

  el.badgeP1.textContent = `O: ${state.p1.lat.toFixed(6)}, ${state.p1.lng.toFixed(6)}`;
  el.badgeP2.textContent = `P: ${state.p2.lat.toFixed(6)}, ${state.p2.lng.toFixed(6)}`;

  const oxy = geotagToOxy(state.p1, state.p2, state.model);
  if (!skipInputUpdate) {
    el.inputX.value = oxy.x.toFixed(2);
    el.inputY.value = oxy.y.toFixed(2);
  }
  el.valDistance.textContent = `${oxy.planarDistance.toFixed(2)} m`;
  el.valAngles.textContent = `${oxy.bearing.toFixed(1)}° / ${oxy.cartesianAngle.toFixed(1)}°`;
  el.geodesicMeta.textContent = `Haversine: ${oxy.geodesicDistance.toFixed(2)} m | Model: ${state.model}`;
  el.payloadPreview.textContent = buildPayload(oxy).trim();

  drawOxyPlane(oxy.x, oxy.y);

  if (triggerAutoSend && state.autoSend && isEsp32Ready()) {
    transmitToEsp32({ autoStart: false });
  }
}

// Map Events
map.on('click', (e) => {
  if (state.activePin === 'p1') {
    state.p1 = { lat: e.latlng.lat, lng: e.latlng.lng };
  } else {
    state.p2 = { lat: e.latlng.lat, lng: e.latlng.lng };
  }
  refreshUi({ triggerAutoSend: true });
});

markerP1.on('drag', (e) => {
  const ll = e.target.getLatLng();
  state.p1 = { lat: ll.lat, lng: ll.lng };
  refreshUi();
});
markerP1.on('dragend', () => refreshUi({ triggerAutoSend: true }));

markerP2.on('drag', (e) => {
  const ll = e.target.getLatLng();
  state.p2 = { lat: ll.lat, lng: ll.lng };
  refreshUi();
});
markerP2.on('dragend', () => refreshUi({ triggerAutoSend: true }));

// Pin & Control Handlers
el.btnModeP1.addEventListener('click', () => {
  state.activePin = 'p1';
  el.btnModeP1.classList.add('active');
  el.btnModeP2.classList.remove('active');
});

el.btnModeP2.addEventListener('click', () => {
  state.activePin = 'p2';
  el.btnModeP2.classList.add('active');
  el.btnModeP1.classList.remove('active');
});

el.btnFrame.addEventListener('click', () => {
  map.fitBounds(
    [
      [state.p1.lat, state.p1.lng],
      [state.p2.lat, state.p2.lng],
    ],
    { padding: [50, 50] }
  );
});

el.btnSwap.addEventListener('click', () => {
  const tmp = state.p1;
  state.p1 = state.p2;
  state.p2 = tmp;
  refreshUi({ triggerAutoSend: true });
});

el.layerSelect.addEventListener('change', (e) => {
  const nextLayer = tileLayers[e.target.value];
  if (!nextLayer) return;
  map.removeLayer(currentTileLayer);
  currentTileLayer = nextLayer;
  currentTileLayer.addTo(map);
});

el.projectionSelect.addEventListener('change', (e) => {
  state.model = e.target.value;
  refreshUi();
});

el.formatSelect.addEventListener('change', (e) => {
  state.format = e.target.value;
  refreshUi();
});

el.chkAutoStart.addEventListener('change', (e) => {
  state.autoStart = e.target.checked;
});

el.chkAutoSend.addEventListener('change', (e) => {
  state.autoSend = e.target.checked;
});

function handleReverseOxyInput() {
  const xVal = parseFloat(el.inputX.value);
  const yVal = parseFloat(el.inputY.value);
  if (Number.isNaN(xVal) || Number.isNaN(yVal)) return;
  state.p2 = oxyToGeotag(state.p1, xVal, yVal, state.model);
  refreshUi({ skipInputUpdate: true, triggerAutoSend: true });
}
el.inputX.addEventListener('change', handleReverseOxyInput);
el.inputY.addEventListener('change', handleReverseOxyInput);

// Tabs
document.querySelectorAll('.tab-btn').forEach((btn) => {
  btn.addEventListener('click', () => {
    document.querySelectorAll('.tab-btn').forEach((b) => b.classList.remove('active'));
    document.querySelectorAll('.tab-content').forEach((c) => c.classList.remove('active'));
    btn.classList.add('active');
    document.getElementById(btn.dataset.tab).classList.add('active');
  });
});

// Place Search or Coordinate Paste
async function searchLocation() {
  const q = el.searchInput.value.trim();
  if (!q) return;

  // Direct "lat, lng" parser
  const coordMatch = q.match(/^(-?\d+(?:\.\d+)?)\s*,\s*(-?\d+(?:\.\d+)?)$/);
  if (coordMatch) {
    const lat = parseFloat(coordMatch[1]);
    const lng = parseFloat(coordMatch[2]);
    if (Math.abs(lat) <= 90 && Math.abs(lng) <= 180) {
      applySearchPoint(lat, lng);
      return;
    }
  }

  try {
    let found = null;
    if (state.googleApiKey) {
      const url = `https://maps.googleapis.com/maps/api/geocode/json?address=${encodeURIComponent(q)}&key=${encodeURIComponent(state.googleApiKey)}`;
      const res = await fetch(url);
      const data = await res.json();
      if (data.results && data.results.length > 0) {
        const loc = data.results[0].geometry.location;
        found = { lat: loc.lat, lng: loc.lng };
      }
    } else {
      const url = `https://nominatim.openstreetmap.org/search?format=json&limit=1&q=${encodeURIComponent(q)}`;
      const res = await fetch(url);
      const data = await res.json();
      if (Array.isArray(data) && data.length > 0) {
        found = { lat: parseFloat(data[0].lat), lng: parseFloat(data[0].lon) };
      }
    }

    if (found) {
      applySearchPoint(found.lat, found.lng);
    } else {
      alert('Location not found.');
    }
  } catch (err) {
    alert(`Search error: ${err.message}`);
  }
}

function applySearchPoint(lat, lng) {
  if (state.activePin === 'p1') {
    state.p1 = { lat, lng };
  } else {
    state.p2 = { lat, lng };
  }
  map.setView([lat, lng], 17);
  refreshUi({ triggerAutoSend: true });
}

el.btnSearch.addEventListener('click', searchLocation);
el.searchInput.addEventListener('keydown', (e) => {
  if (e.key === 'Enter') searchLocation();
});

// Device GPS
el.btnGps.addEventListener('click', () => {
  if (!navigator.geolocation) {
    alert('Geolocation is not supported in this browser.');
    return;
  }
  navigator.geolocation.getCurrentPosition(
    (pos) => applySearchPoint(pos.coords.latitude, pos.coords.longitude),
    (err) => alert(`GPS error: ${err.message}`),
    { enableHighAccuracy: true, timeout: 10000 }
  );
});

// API Key Modal
el.btnApiKey.addEventListener('click', () => {
  el.googleApiKeyInput.value = state.googleApiKey;
  el.apiKeyModal.classList.remove('hidden');
});
el.btnCloseModal.addEventListener('click', () => el.apiKeyModal.classList.add('hidden'));
el.btnSaveApiKey.addEventListener('click', () => {
  state.googleApiKey = el.googleApiKeyInput.value.trim();
  localStorage.setItem('geo_oxy_gmaps_key', state.googleApiKey);
  el.apiKeyModal.classList.add('hidden');
});

// Web Bluetooth + Simulator (Nordic UART: RX=Write, TX=Notify STM32/ACK)
function appendStmLine(line) {
  if (!line) return;
  if (!state.stmHasLogs) {
    el.stmTelemetryLog.innerHTML = '';
    state.stmHasLogs = true;
  }
  const row = document.createElement('div');
  row.textContent = line;
  el.stmTelemetryLog.prepend(row);
  while (el.stmTelemetryLog.children.length > 80) {
    el.stmTelemetryLog.removeChild(el.stmTelemetryLog.lastChild);
  }
}

function updateL2Banner(payload) {
  if (!payload || !el.l2StatusBanner) return;
  if (payload !== state.l2LastStatus) {
    state.l2LastStatus = payload;
    logBle(`L2 -> ${payload}`);
    if (navigator.vibrate && payload.startsWith('TOR:')) {
      navigator.vibrate([120, 60, 120]);
    }
  }
  el.l2StatusBanner.textContent = payload;
  el.l2StatusBanner.classList.remove('l2-manual', 'l2-cruise', 'l2-warn', 'l2-tor', 'l2-done');
  if (payload.startsWith('TOR:') || payload.startsWith('STATE:RED_WAIT')) {
    el.l2StatusBanner.classList.add('l2-tor');
  } else if (payload.startsWith('WARN:') || payload.startsWith('STATE:L2_AVOID')) {
    el.l2StatusBanner.classList.add('l2-warn');
  } else if (payload.startsWith('DONE:')) {
    el.l2StatusBanner.classList.add('l2-done');
  } else if (payload.startsWith('STATE:L2_')) {
    el.l2StatusBanner.classList.add('l2-cruise');
  } else {
    el.l2StatusBanner.classList.add('l2-manual');
  }
  if (el.btnRcAuto) {
    const isAutoRunning = payload.startsWith('STATE:L2_') || payload.startsWith('WARN:') || payload.startsWith('STATE:RED_WAIT');
    el.btnRcAuto.classList.toggle('active-auto', isAutoRunning);
  }
}

// ---- Live hardware readiness (STM32 'HW:' line) ----
function parseHwLine(payload) {
  const hw = state.hw;
  payload.split(',').forEach((pair) => {
    const eq = pair.indexOf('=');
    if (eq < 0) return;
    const key = pair.slice(0, eq).trim();
    const val = Number(pair.slice(eq + 1).trim());
    if (Number.isNaN(val)) return;
    switch (key) {
      case 'rdy': hw.rdy = val === 1; break;
      case 'imu': hw.imu = val === 1; break;
      case 'cal': hw.cal = val === 1; break;
      case 'mag': hw.mag = val === 1; break;
      case 'tof': hw.tof = val === 1; break;
      case 'npu': hw.npu = val === 1; break;
      case 'lcd': hw.lcd = val === 1; break;
      case 'hdg': hw.hdg = val; break;
      case 'd': hw.d = val; break;
      case 'cap':
        hw.cap = val === 1;
        setAutoCaptureUi(hw.cap);
        break;
      default: break;
    }
  });
  hw.received = true;
  hw.lastHwMs = Date.now();
  hw.lastStmMs = hw.lastHwMs;
  renderHwStatus();
}

function setChip(chip, cls, label) {
  if (!chip) return;
  const keepOpt = chip.classList.contains('opt');
  chip.className = `hw-chip ${cls}${keepOpt ? ' opt' : ''}`;
  chip.innerHTML = `<i class="hw-dot"></i>${label}`;
}

function renderHwStatus() {
  const hw = state.hw;
  const now = Date.now();
  const realConnected = !!(state.bleDevice && state.bleDevice.gatt && state.bleDevice.gatt.connected);
  const bleOk = realConnected || state.simMode;
  const stmOk = bleOk && now - hw.lastStmMs <= HW_STALE_MS;
  const hwFresh = bleOk && hw.received && now - hw.lastHwMs <= HW_STALE_MS;

  setChip(el.chipBle, realConnected ? 'ok' : state.simMode ? 'warn' : 'off', state.simMode && !realConnected ? 'BLE SIM' : 'BLE');

  if (!bleOk) {
    setChip(el.chipStm, 'off', 'STM32');
  } else {
    setChip(el.chipStm, stmOk ? 'ok' : 'err', stmOk ? 'STM32' : 'STM32 ?');
  }

  if (!hwFresh) {
    const idle = bleOk ? 'warn' : 'off';
    setChip(el.chipImu, idle, 'IMU');
    setChip(el.chipMag, idle, 'MAG');
    setChip(el.chipTof, idle, 'ToF');
    setChip(el.chipNpu, idle, 'NPU');
    setChip(el.chipLcd, 'off', 'LCD');
    el.hwQuickMeta.textContent = 'HDG: ---°';
    el.hwSummaryBadge.className = `hw-summary ${bleOk ? 'warn' : 'off'}`;
    el.hwSummaryBadge.textContent = bleOk ? (stmOk ? 'CHỜ TRẠNG THÁI' : 'CHỜ STM32') : 'CHƯA KẾT NỐI';
    return;
  }

  setChip(el.chipImu, hw.imu ? (hw.cal ? 'ok' : 'warn') : 'err', hw.imu ? (hw.cal ? 'IMU' : 'IMU CAL') : 'IMU ✕');
  setChip(el.chipMag, hw.mag ? 'ok' : 'warn', hw.mag ? 'MAG' : 'MAG ✕');
  if (hw.tof) {
    const label = hw.d >= 8190 ? 'ToF CLR' : `ToF ${Math.round(hw.d / 10)}cm`;
    setChip(el.chipTof, 'ok', label);
  } else {
    setChip(el.chipTof, 'err', 'ToF ✕');
  }
  setChip(el.chipNpu, hw.npu ? 'ok' : 'warn', hw.npu ? 'NPU' : 'NPU ✕');
  setChip(el.chipLcd, hw.lcd ? 'ok' : 'off', 'LCD');
  el.hwQuickMeta.textContent = hw.hdg === null ? 'HDG: ---°' : `HDG: ${String(hw.hdg).padStart(3, '0')}°`;

  if (hw.rdy && hw.npu) {
    el.hwSummaryBadge.className = 'hw-summary ok';
    el.hwSummaryBadge.textContent = 'SẴN SÀNG';
  } else if (hw.rdy) {
    el.hwSummaryBadge.className = 'hw-summary warn';
    el.hwSummaryBadge.textContent = 'SẴN SÀNG (CHỜ NPU)';
  } else {
    el.hwSummaryBadge.className = 'hw-summary warn';
    el.hwSummaryBadge.textContent = 'CHỜ CẢM BIẾN';
  }
}

function dispatchTelemetryLine(line) {
  if (!line) return;
  if (line.startsWith('HW:')) {
    parseHwLine(line.slice(3));
    return;
  }
  if (!line.startsWith('ACK:') && !line.startsWith('ERR:')) {
    state.hw.lastStmMs = Date.now();
    renderHwStatus();
  }
  if (line.startsWith('L2:')) {
    updateL2Banner(line.slice(3));
  } else if (line.startsWith('ACK:CAP=')) {
    const capOn = line.slice(8).trim() === '1';
    setAutoCaptureUi(capOn);
    logBle(`ESP32 -> ${line}`);
  } else if (line.startsWith('STM:CAP=')) {
    const capOn = line.slice(8).trim() === '1';
    setAutoCaptureUi(capOn);
    appendStmLine(line);
  } else if (line.startsWith('ACK:') || line.startsWith('ERR:') || line.startsWith('STM:')) {
    logBle(`ESP32 -> ${line}`);
  } else {
    appendStmLine(line);
  }
}

function handleNotifyChunk(text) {
  state.txNotifyBuffer += text;
  while (state.txNotifyBuffer.includes('\n')) {
    const idx = state.txNotifyBuffer.indexOf('\n');
    const line = state.txNotifyBuffer.slice(0, idx).trim();
    state.txNotifyBuffer = state.txNotifyBuffer.slice(idx + 1);
    dispatchTelemetryLine(line);
  }
  if (state.txNotifyBuffer.length > 256) {
    const line = state.txNotifyBuffer.trim();
    state.txNotifyBuffer = '';
    dispatchTelemetryLine(line);
  }
}

function isEsp32Ready() {
  return state.simMode || (state.bleDevice && state.bleDevice.gatt.connected && state.bleRxChar);
}

function updateBleButtons() {
  const ready = isEsp32Ready();
  el.btnBleSend.disabled = !ready;
  el.btnBleDisconnect.disabled = !(state.bleDevice && state.bleDevice.gatt.connected);

  el.bleStatusDot.classList.remove('connected', 'sim');
  if (state.bleDevice && state.bleDevice.gatt.connected) {
    el.bleStatusDot.classList.add('connected');
  } else if (state.simMode) {
    el.bleStatusDot.classList.add('sim');
  }
  renderHwStatus();
}

// Virtual STM32 status packets so the readiness bar can be tested without hardware
function setSimHwTimer(enabled) {
  if (state.simHwTimer) {
    clearInterval(state.simHwTimer);
    state.simHwTimer = null;
  }
  if (!enabled) return;
  const tick = () => {
    const realConnected = !!(state.bleDevice && state.bleDevice.gatt && state.bleDevice.gatt.connected);
    if (realConnected) return;
    const d = 120 + Math.floor(Math.random() * 60);
    parseHwLine(`rdy=1,imu=1,cal=1,mag=1,tof=1,npu=1,lcd=0,hdg=299,d=${d * 10 > 8190 ? 8190 : d * 10}`);
  };
  tick();
  state.simHwTimer = setInterval(tick, 500);
}

el.chkSimMode.addEventListener('change', (e) => {
  state.simMode = e.target.checked;
  logBle(state.simMode ? 'Simulator mode enabled (virtual ESP32-RC-Receiver)' : 'Simulator mode disabled');
  if (!state.simMode) state.hw = newHwState();
  setSimHwTimer(state.simMode);
  updateBleButtons();
});

async function connectEsp32Ble() {
  if (!navigator.bluetooth) {
    logBle('Web Bluetooth API unavailable (requires Chrome/Edge on HTTPS or localhost). Use Simulator or Flutter app.');
    alert('Web Bluetooth API is not supported in this browser/context. Use Chrome on Android/Desktop via HTTPS or localhost, or enable ESP32 Simulator.');
    return;
  }

  try {
    logBle(`Requesting BLE device (${BLE_DEVICE_NAME})...`);
    const device = await navigator.bluetooth.requestDevice({
      filters: [{ services: [BLE_SERVICE_UUID] }, { namePrefix: 'ESP32' }],
      optionalServices: [BLE_SERVICE_UUID],
    });

    state.bleDevice = device;
    device.addEventListener('gattserverdisconnected', () => {
      logBle('BLE device disconnected');
      state.bleRxChar = null;
      state.bleTxChar = null;
      state.txNotifyBuffer = '';
      state.txOxyPending = null;
      state.hw = newHwState();
      updateBleButtons();
    });

    logBle(`Connecting to ${device.name || device.id}...`);
    const server = await device.gatt.connect();
    const service = await server.getPrimaryService(BLE_SERVICE_UUID);
    const rxChar = await service.getCharacteristic(BLE_RX_CHAR_UUID);
    state.bleRxChar = rxChar;

    try {
      const txChar = await service.getCharacteristic(BLE_TX_CHAR_UUID);
      state.bleTxChar = txChar;
      if (txChar.properties.notify) {
        await txChar.startNotifications();
        txChar.addEventListener('characteristicvaluechanged', (ev) => {
          const text = new TextDecoder().decode(ev.target.value);
          if (text) handleNotifyChunk(text);
        });
      }
    } catch (txErr) {
      logBle(`TX Notify optional warning: ${txErr.message}`);
    }

    logBle('Connected to Nordic UART (Oxy + RC + STM32)');
    updateBleButtons();
  } catch (err) {
    logBle(`BLE error: ${err.message}`);
    updateBleButtons();
  }
}

function disconnectEsp32Ble() {
  if (state.bleDevice && state.bleDevice.gatt.connected) {
    state.bleDevice.gatt.disconnect();
  }
  state.bleRxChar = null;
  state.bleTxChar = null;
  state.txNotifyBuffer = '';
  state.txOxyPending = null;
  state.hw = newHwState();
  updateBleButtons();
}

function enqueueBleRxWrite(fn) {
  const next = state.bleWriteQueue.then(fn, fn);
  state.bleWriteQueue = next.catch(() => {});
  return next;
}

async function writeRxBytes(rxChar, bytes) {
  if (rxChar.properties.write) {
    await rxChar.writeValueWithResponse(bytes);
  } else {
    await rxChar.writeValueWithoutResponse(bytes);
  }
}

function setAutoCaptureUi(on) {
  state.autoCaptureOn = !!on;
  if (el.btnAutoCapture) {
    el.btnAutoCapture.classList.toggle('active-rec', state.autoCaptureOn);
    el.btnAutoCapture.textContent = state.autoCaptureOn ? 'REC SD ●' : 'Auto Capture';
  }
}

async function sendBleControlPacket(packet, label) {
  if (state.simMode && !(state.bleDevice && state.bleDevice.gatt.connected)) {
    logBle(`[SIM CTRL TX] ${packet} (${label})`);
    if (packet === '!BR1') {
      appendStmLine('SIM: NRST PULSE SENT');
      updateL2Banner('STATE:MANUAL');
    } else if (packet === '!BC1' || packet === '!BC0') {
      const capOn = packet === '!BC1';
      setAutoCaptureUi(capOn);
      appendStmLine(`STM:CAP=${capOn ? 1 : 0}`);
    }
    return;
  }

  if (!state.bleRxChar) {
    logBle(`${label} skipped: not connected to ESP32`);
    return;
  }

  try {
    await enqueueBleRxWrite(async () => {
      if (!state.bleRxChar) return;
      const bytes = new TextEncoder().encode(packet);
      await writeRxBytes(state.bleRxChar, bytes);
      logBle(`CTRL TX -> ${packet} (${label})`);
    });
  } catch (err) {
    logBle(`${label} TX error: ${err.message}`);
  }
}

async function sendRcCommand(buttonCode, pressed) {
  const packet = `!B${buttonCode}${pressed ? '1' : '0'}`;

  if (state.simMode && !(state.bleDevice && state.bleDevice.gatt.connected)) {
    const cmdMap = { '5': 'F', '6': 'B', '7': 'L', '8': 'R', 'A': 'A', '1': 'A', '2': '2' };
    const uartChar = (!pressed && buttonCode !== 'A' && buttonCode !== '1') ? 'S' : (cmdMap[buttonCode] || 'S');
    logBle(`[SIM RC TX] ${packet} -> STM32 '${uartChar}'`);
    appendStmLine(`STM32 RX CMD: ${uartChar}`);
    if (uartChar === 'A') updateL2Banner('STATE:L2_CRUISE,d=1500,rc=A');
    else if (uartChar === 'S' || uartChar === 'F' || uartChar === 'B' || uartChar === 'L' || uartChar === 'R') {
      updateL2Banner(`STATE:MANUAL,d=1500,rc=${uartChar}`);
    }
    return;
  }

  if (!state.bleRxChar) {
    logBle('RC skipped: not connected to ESP32');
    return;
  }

  try {
    await enqueueBleRxWrite(async () => {
      if (!state.bleRxChar) return;
      const bytes = new TextEncoder().encode(packet);
      if (buttonCode !== 'A' && state.bleRxChar.properties.writeWithoutResponse) {
        await state.bleRxChar.writeValueWithoutResponse(bytes);
      } else {
        await writeRxBytes(state.bleRxChar, bytes);
      }
      logBle(`RC TX -> ${packet}`);
    });
  } catch (err) {
    logBle(`RC TX error: ${err.message}`);
  }
}

async function transmitToEsp32({ autoStart = state.autoStart } = {}) {
  const oxy = geotagToOxy(state.p1, state.p2, state.model);
  const payload = buildPayload(oxy);

  if (state.simMode && !(state.bleDevice && state.bleDevice.gatt.connected)) {
    logBle(`[SIM TX] ${payload.trim()}`);
    setTimeout(() => {
      const ack = `ACK:OXY,${oxy.x.toFixed(3)},${oxy.y.toFixed(3)},${oxy.planarDistance.toFixed(3)},${oxy.bearing.toFixed(2)}`;
      logBle(`[SIM ESP32] ${ack}`);
      appendStmLine(`STM32 TARGET: X=${oxy.x.toFixed(2)}m Y=${oxy.y.toFixed(2)}m`);
      if (autoStart) {
        logBle("[SIM RC TX] !BA1 -> STM32 'A'");
        updateL2Banner('STATE:L2_CRUISE,d=1500,rc=A');
      }
    }, 60);
    return;
  }

  if (!state.bleRxChar) {
    logBle('Not connected to ESP32');
    return;
  }

  // Coalesce rapid updates so concurrent GATT writes never interleave 20B chunks
  const alreadyQueued = state.txOxyPending !== null;
  state.txOxyPending = { payload, autoStart };
  if (alreadyQueued) return;

  enqueueBleRxWrite(async () => {
    while (state.txOxyPending !== null) {
      const req = state.txOxyPending;
      state.txOxyPending = null;
      const rxChar = state.bleRxChar;
      if (!rxChar) break;
      try {
        const encoder = new TextEncoder();
        const bytes = encoder.encode(req.payload);
        // 20-byte chunks work universally across default Web Bluetooth ATT MTU
        const chunkSize = 20;
        for (let i = 0; i < bytes.length; i += chunkSize) {
          const slice = bytes.slice(i, i + chunkSize);
          await writeRxBytes(rxChar, slice);
        }
        logBle(`OXY TX (${bytes.length}B) -> ${req.payload.trim()}`);

        // Wait for ESP32 Serial1 @20kbaud to finish shifting OXY frame, then engage Auto ('A')
        if (req.autoStart && state.txOxyPending === null && state.bleRxChar === rxChar) {
          await new Promise((r) => setTimeout(r, 65));
          if (state.txOxyPending === null && state.bleRxChar === rxChar) {
            await writeRxBytes(rxChar, encoder.encode('!BA1'));
            logBle('RC TX -> !BA1 (AUTO)');
          }
        }
      } catch (err) {
        logBle(`TX failed: ${err.message}`);
      }
    }
  });
}

el.btnBleConnect.addEventListener('click', connectEsp32Ble);
el.btnBleDisconnect.addEventListener('click', disconnectEsp32Ble);
el.btnBleSend.addEventListener('click', () => transmitToEsp32({ autoStart: state.autoStart }));
el.btnQuickSend.addEventListener('click', () => {
  if (!isEsp32Ready()) {
    document.querySelector('[data-tab="bleTab"]').click();
    logBle('Connect ESP32 BLE or enable Simulator first.');
    return;
  }
  transmitToEsp32({ autoStart: state.autoStart });
});
el.btnRcSendOxy.addEventListener('click', () => {
  if (!isEsp32Ready()) {
    document.querySelector('[data-tab="bleTab"]').click();
    logBle('Connect ESP32 BLE or enable Simulator first.');
    return;
  }
  transmitToEsp32({ autoStart: state.autoStart });
});
el.btnClearStm.addEventListener('click', () => {
  state.stmHasLogs = false;
  el.stmTelemetryLog.textContent = 'Waiting for STM32 UART...';
});
if (el.btnStmReset) {
  el.btnStmReset.addEventListener('click', () => sendBleControlPacket('!BR1', 'STM32 NRST Reset'));
}
if (el.btnAutoCapture) {
  el.btnAutoCapture.addEventListener('click', () => {
    const nextOn = !state.autoCaptureOn;
    sendBleControlPacket(nextOn ? '!BC1' : '!BC0', nextOn ? 'Auto Capture ON' : 'Auto Capture OFF');
  });
}
el.btnRcStop.addEventListener('click', () => sendRcCommand('5', false));
el.btnRcAuto.addEventListener('click', () => sendRcCommand('A', true));

document.querySelectorAll('[data-rc-btn]').forEach((btn) => {
  const code = btn.dataset.rcBtn;
  let active = false;
  const press = (e) => {
    e.preventDefault();
    if (active) return;
    active = true;
    btn.classList.add('active');
    sendRcCommand(code, true);
  };
  const release = (e) => {
    if (!active) return;
    e.preventDefault();
    active = false;
    btn.classList.remove('active');
    sendRcCommand(code, false);
  };
  btn.addEventListener('pointerdown', press);
  btn.addEventListener('pointerup', release);
  btn.addEventListener('pointercancel', release);
  btn.addEventListener('pointerleave', release);
});

// PWA Service Worker & Android 13 / MIUI 14 Install Helper
let deferredInstallPrompt = null;

if ('serviceWorker' in navigator) {
  window.addEventListener('load', () => {
    navigator.serviceWorker.register('./sw.js').catch((err) => {
      logBle(`SW registration skipped: ${err.message}`);
    });
  });
}

window.addEventListener('beforeinstallprompt', (e) => {
  e.preventDefault();
  deferredInstallPrompt = e;
  el.btnInstallApp.textContent = 'Install App';
});

function refreshInstallModalState() {
  el.txtOriginUrl.textContent = window.location.origin;
  if (window.isSecureContext) {
    el.secureOriginAlert.className = 'setup-alert ok';
    el.secureOriginAlert.textContent =
      'Secure context active: Web Bluetooth, GPS, and PWA install are enabled.';
  } else {
    el.secureOriginAlert.className = 'setup-alert warn';
    el.secureOriginAlert.textContent =
      'Opened on plain HTTP LAN origin. Complete Step 1 below in Chrome to enable Web Bluetooth & PWA install.';
  }
  el.btnTriggerInstall.textContent = deferredInstallPrompt
    ? 'Install PWA Now'
    : 'Install via Chrome ⋮ Menu';
}

async function copyTextHelper(text, btn) {
  try {
    await navigator.clipboard.writeText(text);
    const prev = btn.textContent;
    btn.textContent = 'Copied!';
    setTimeout(() => {
      btn.textContent = prev;
    }, 1500);
  } catch {
    window.prompt('Copy this value:', text);
  }
}

el.btnInstallApp.addEventListener('click', () => {
  refreshInstallModalState();
  el.installModal.classList.remove('hidden');
});

el.btnCloseInstallModal.addEventListener('click', () => {
  el.installModal.classList.add('hidden');
});

el.btnCopyOrigin.addEventListener('click', () => {
  copyTextHelper(window.location.origin, el.btnCopyOrigin);
});

el.btnCopyFlag.addEventListener('click', () => {
  copyTextHelper(
    'chrome://flags/#unsafely-treat-insecure-origin-as-secure',
    el.btnCopyFlag
  );
});

el.btnTriggerInstall.addEventListener('click', async () => {
  if (deferredInstallPrompt) {
    deferredInstallPrompt.prompt();
    await deferredInstallPrompt.userChoice;
    deferredInstallPrompt = null;
    el.installModal.classList.add('hidden');
  } else {
    alert(
      'In Chrome on Android: tap the top-right ⋮ menu -> "Install app" or "Add to Home screen". (Make sure MIUI "Home screen shortcuts" permission is Allowed for Chrome.)'
    );
  }
});

setInterval(renderHwStatus, 1000);

// Initial render
logBle('Ready. Select 2 points on the map, then connect ESP32 BLE or enable Simulator.');
updateBleButtons();
refreshUi();
