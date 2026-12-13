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
 *   node scripts/broadcast_alert.js --stop              # Detener y limpiar alerta inmediatamente
 */

const PROJECT_ID = 'via-libre-38d87';
const FIRESTORE_DOC_URL = `https://firestore.googleapis.com/v1/projects/${PROJECT_ID}/databases/(default)/documents/locations/simulacro_global`;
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

async function pushBroadcastTick({ lat, lng, speedKmh, simulatedDistance }) {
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
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(firestoreBody),
  }).catch(() => null);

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

  const rtdbPromise = fetch(RTDB_DOC_URL, {
    method: 'PUT',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(rtdbBody),
  }).catch(() => null);

  await Promise.all([fsPromise, rtdbPromise]);
}

async function stopBroadcastAlert() {
  console.log('\n🧹 Limpiando alerta de simulacro en la plataforma...');
  await Promise.all([
    fetch(FIRESTORE_DOC_URL, { method: 'DELETE' }).catch(() => null),
    fetch(RTDB_DOC_URL, { method: 'DELETE' }).catch(() => null),
  ]);
  console.log('✅ Alerta global desactivada y limpiada en todos los dispositivos.');
}

async function runSimulation() {
  if (args.stop === 'true') {
    await stopBroadcastAlert();
    return;
  }

  console.log('============================================================');
  console.log('🚨 VÍA LIBRE — SIMULACRO DE ALERTA GLOBAL EN PLATAFORMA 🚨');
  console.log('============================================================');
  console.log(`📍 Coordenadas base : (${baseLat}, ${baseLng})`);
  console.log(`⏱️  Duración total   : ${durationSec} segundos`);
  console.log('📡 Transmitiendo a todos los conductores conectados...\n');

  // Capturar Ctrl+C para no dejar la alerta encendida si se cancela manualmente
  process.on('SIGINT', async () => {
    await stopBroadcastAlert();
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
    });

    console.log(
      `[t=${String(sec + 1).padStart(2, '0')}s/${durationSec}s] Distancia simulada: ~${simulatedDistance} m | Fase: ${phase}`,
    );

    await new Promise((r) => setTimeout(r, 1000));
  }

  await stopBroadcastAlert();
}

runSimulation().catch((err) => {
  console.error('❌ Error en el script de alerta:', err);
  process.exit(1);
});
