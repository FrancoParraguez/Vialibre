#!/usr/bin/env node
/**
 * scripts/broadcast_alert.js
 * Script de Simulacro / Alerta Global para Vía Libre.
 *
 * Emite una emergencia activa de prueba hacia Firebase (Cloud Firestore `locations/simulacro_global`
 * y Firebase Realtime Database `active_emergencies/simulacro_global`), activando el AlertOverlay
 * (Amarillo Anticipación -> Rojo Crítico) y la notificación sonora hands-free en TODOS los
 * dispositivos conectados a la plataforma.
 *
 * Uso:
 *   node scripts/broadcast_alert.js                     # Simulacro completo de 15 segundos
 *   node scripts/broadcast_alert.js --duration=30       # Simulacro de 30 segundos
 *   node scripts/broadcast_alert.js --lat=-33.047 --lng=-71.612
 *   node scripts/broadcast_alert.js --email=... --password=...
 *   node scripts/broadcast_alert.js --stop              # Detener y limpiar alerta de simulacro
 *   node scripts/broadcast_alert.js --clean-all         # Limpiar TODAS las alertas y emergencias activas
 */

const PROJECT_ID = 'via-libre-38d87';
const FIREBASE_WEB_API_KEY = 'AIzaSyB54NiYLcZhHSTGQZRBiWQUrzGznTfaOc0';
const AUTH_SIGNIN_URL = `https://identitytoolkit.googleapis.com/v1/accounts:signInWithPassword?key=${FIREBASE_WEB_API_KEY}`;
const FIRESTORE_BASE_URL = `https://firestore.googleapis.com/v1/projects/${PROJECT_ID}/databases/(default)/documents`;
const FIRESTORE_DOC_URL = `${FIRESTORE_BASE_URL}/locations/simulacro_global`;
const RTDB_DOC_URL = `https://${PROJECT_ID}-default-rtdb.firebaseio.com/active_emergencies/simulacro_global.json`;

// Parsear argumentos CLI
const args = Object.fromEntries(
  process.argv.slice(2).map((arg) => {
    const clean = arg.replace(/^--/, '');
    const [k, v] = clean.split('=');
    return [k, v ?? 'true'];
  }),
);

// Coordenadas por defecto (Valparaíso / Viña del Mar)
const baseLat = parseFloat(args.lat ?? '-33.0472');
const baseLng = parseFloat(args.lng ?? '-71.6127');
const durationSec = parseInt(args.duration ?? '15', 10);

// Credenciales de prueba (pueden sobreescribirse por CLI o variables de entorno)
const authEmail = args.email ?? process.env.VIALIBRE_EMAIL ?? 's.test@test.cl';
const authPassword = args.password ?? process.env.VIALIBRE_PASSWORD ?? 'pass123';

let activeIdToken = null;

async function signInFirebase(email, password) {
  const res = await fetch(AUTH_SIGNIN_URL, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({
      email,
      password,
      returnSecureToken: true,
    }),
  });

  const data = await res.json();
  if (!res.ok) {
    const msg = data?.error?.message ?? `HTTP ${res.status}`;
    throw new Error(`Error al autenticar en Firebase Auth (${email}): ${msg}`);
  }

  return { idToken: data.idToken, uid: data.localId };
}

async function pushBroadcastTick({ lat, lng, speedKmh, simulatedDistance, idToken }) {
  const nowIso = new Date().toISOString();

  // 1. Publicar en Cloud Firestore (locations/simulacro_global)
  const firestoreBody = {
    fields: {
      id: { stringValue: `broadcast_sim_${Math.round(simulatedDistance)}` },
      owner_id: { stringValue: 'simulacro_global' },
      lat: { doubleValue: lat },
      lng: { doubleValue: lng },
      speed_kmh: { doubleValue: speedKmh },
      heading: { doubleValue: 90.0 },
      accuracy: { doubleValue: 5.0 },
      broadcast: { booleanValue: true },
      simulated_distance: { doubleValue: simulatedDistance },
      timestamp: { stringValue: nowIso },
    },
  };

  const fsPromise = fetch(FIRESTORE_DOC_URL, {
    method: 'PATCH',
    headers: {
      'Content-Type': 'application/json',
      Authorization: `Bearer ${idToken}`,
    },
    body: JSON.stringify(firestoreBody),
  });

  // 2. Publicar también en Realtime Database (si la instancia está activa)
  const rtdbBody = {
    vehicle_id: 'SIMULACRO-01',
    driver_uid: 'simulacro_global',
    timestamp_inicio: nowIso,
    has_fixed_destination: false,
    current_location: {
      id: `broadcast_sim_${Math.round(simulatedDistance)}`,
      owner_id: 'simulacro_global',
      lat,
      lng,
      speed_kmh: speedKmh,
      heading: 90.0,
      accuracy: 5.0,
      broadcast: true,
      simulated_distance: simulatedDistance,
      timestamp: nowIso,
    },
  };

  const rtdbPromise = fetch(`${RTDB_DOC_URL}?auth=${encodeURIComponent(idToken)}`, {
    method: 'PUT',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(rtdbBody),
  }).catch(() => null);

  const [fsRes] = await Promise.all([fsPromise, rtdbPromise]);

  if (!fsRes.ok) {
    const errText = await fsRes.text();
    throw new Error(`Firestore PATCH falló (${fsRes.status}): ${errText}`);
  }
}

async function stopBroadcastAlert(idToken) {
  console.log('\n🧹 Limpiando alerta de simulacro en la plataforma...');
  if (!idToken) return;

  const [fsRes] = await Promise.all([
    fetch(FIRESTORE_DOC_URL, {
      method: 'DELETE',
      headers: { Authorization: `Bearer ${idToken}` },
    }),
    fetch(`${RTDB_DOC_URL}?auth=${encodeURIComponent(idToken)}`, {
      method: 'DELETE',
    }).catch(() => null),
  ]);

  if (!fsRes.ok && fsRes.status !== 404) {
    const errText = await fsRes.text();
    console.error(`⚠️  No se pudo limpiar Firestore (${fsRes.status}): ${errText}`);
    return;
  }

  console.log('✅ Alerta global desactivada y limpiada en todos los dispositivos.');
}

async function cleanAllActiveEmergencies(idToken) {
  console.log('\n🧹 Limpiando TODAS las ubicaciones y emergencias activas en Firestore...');
  const headers = {
    'Content-Type': 'application/json',
    Authorization: `Bearer ${idToken}`,
  };

  // 1. Eliminar todos los documentos de `locations`
  const locRes = await fetch(`${FIRESTORE_BASE_URL}/locations?pageSize=300`, { headers });
  if (!locRes.ok) {
    throw new Error(`Error al listar locations (${locRes.status}): ${await locRes.text()}`);
  }
  const locData = await locRes.json();
  const locs = locData.documents ?? [];
  let deletedLocs = 0;
  for (const doc of locs) {
    const docId = doc.name.split('/').pop();
    const delRes = await fetch(`${FIRESTORE_BASE_URL}/locations/${encodeURIComponent(docId)}`, {
      method: 'DELETE',
      headers,
    });
    if (delRes.ok) deletedLocs++;
  }

  // 2. Marcar como `inactiva` todas las `emergencies` con `estado == "activa"`
  const emRes = await fetch(`${FIRESTORE_BASE_URL}/emergencies?pageSize=300`, { headers });
  if (!emRes.ok) {
    throw new Error(`Error al listar emergencies (${emRes.status}): ${await emRes.text()}`);
  }
  const emData = await emRes.json();
  const actives = (emData.documents ?? []).filter(
    (d) => d.fields?.estado?.stringValue === 'activa',
  );
  const nowIso = new Date().toISOString();
  let closedEmergencies = 0;
  for (const doc of actives) {
    const docId = doc.name.split('/').pop();
    const patchRes = await fetch(
      `${FIRESTORE_BASE_URL}/emergencies/${encodeURIComponent(docId)}?updateMask.fieldPaths=estado&updateMask.fieldPaths=timestamp_fin`,
      {
        method: 'PATCH',
        headers,
        body: JSON.stringify({
          fields: {
            estado: { stringValue: 'inactiva' },
            timestamp_fin: { stringValue: nowIso },
          },
        }),
      },
    );
    if (patchRes.ok) closedEmergencies++;
  }

  // 3. Limpiar RTDB en best-effort
  await fetch(`${RTDB_DOC_URL}?auth=${encodeURIComponent(idToken)}`, {
    method: 'DELETE',
  }).catch(() => null);

  console.log(
    `✅ Limpieza total completada: ${deletedLocs} ubicación(es) eliminada(s) y ${closedEmergencies} emergencia(s) cerrada(s).`,
  );
}

async function runSimulation() {
  const { idToken, uid } = await signInFirebase(authEmail, authPassword);
  activeIdToken = idToken;

  if (args['clean-all'] === 'true' || args['stop-all'] === 'true' || args.stop === 'all') {
    await cleanAllActiveEmergencies(activeIdToken);
    return;
  }

  if (args.stop === 'true') {
    await stopBroadcastAlert(activeIdToken);
    return;
  }

  console.log('============================================================');
  console.log('🚨 VÍA LIBRE — SIMULACRO DE ALERTA GLOBAL EN PLATAFORMA 🚨');
  console.log('============================================================');
  console.log(`🔑 Autenticado como : ${authEmail} (${uid})`);
  console.log(`📍 Coordenadas base : (${baseLat}, ${baseLng})`);
  console.log(`⏱️  Duración total   : ${durationSec} segundos`);
  console.log('📡 Transmitiendo a todos los conductores conectados...\n');

  // Capturar Ctrl+C para no dejar la alerta encendida si se cancela manualmente
  process.on('SIGINT', async () => {
    await stopBroadcastAlert(activeIdToken);
    process.exit(0);
  });

  for (let sec = 0; sec < durationSec; sec++) {
    // Primera mitad: Fase Anticipación (Amarillo, ~260m -> 150m)
    // Segunda mitad: Fase Crítica (Rojo Bermellón, <= 30% del radio: ~110m -> 45m)
    const progress = sec / Math.max(durationSec - 1, 1);
    const simulatedDistance = Math.round(280 - progress * 235); // de 280 m baja a 45 m
    const phase =
      simulatedDistance <= 120
        ? '🔴 CRÍTICA (EMERGENCIA INMINENTE)'
        : '🟡 ANTICIPACIÓN (Vehículo acercándose)';

    // Desplazar ligeramente la coordenada para simular movimiento en el mapa
    const currentLat = baseLat - (1 - progress) * 0.0025;
    const currentLng = baseLng;

    await pushBroadcastTick({
      lat: currentLat,
      lng: currentLng,
      speedKmh: 95.0,
      simulatedDistance,
      idToken: activeIdToken,
    });

    console.log(
      `[t=${String(sec + 1).padStart(2, '0')}s/${durationSec}s] Distancia simulada: ~${simulatedDistance} m | Fase: ${phase}`,
    );

    await new Promise((r) => setTimeout(r, 1000));
  }

  await stopBroadcastAlert(activeIdToken);
}

runSimulation().catch((err) => {
  console.error('❌ Error en el script de alerta:', err);
  process.exit(1);
});
