// lib/services/monitoring_controller.dart
// Orquesta el ciclo de vida del monitoreo de geofencing para el conductor
// particular. Centraliza la lógica que antes estaba dispersa en home_screen.
//
// El particular NUNCA escribe en Firebase (spec R7.1):
//   - No llama startPublishingLocation.
//   - No escribe en active_locations ni active_emergencies.
//
// Requisitos cubiertos: R3.1, R5.4, R5.5, R5.6, R6.5, R7.1.

import 'dart:async';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:geolocator/geolocator.dart';

import '../models/location_model.dart';
import 'geofencing_service.dart';
import 'location_service.dart';
import 'notification_service.dart';
import 'permission_status_service.dart';
import 'readiness_state.dart';

// ── Estados del monitoreo ─────────────────────────────────────────
enum MonitoringState {
  sinPermisos,   // permisos faltantes → no puede monitorear
  listo,         // permisos ok, esperando startMonitoring()
  monitoreando,  // GPS activo, escuchando emergencias
  alertando,     // conductor dentro del radio de una emergencia
}

// ── MonitoringController ──────────────────────────────────────────
class MonitoringController {
  // Dependencias inyectadas
  final LocationService _locationSvc;
  final GeofencingService _geofenceSvc;
  final NotificationService _notifSvc;
  final PermissionStatusService _permissionStatusSvc;

  MonitoringController(
    this._locationSvc,
    this._geofenceSvc,
    this._notifSvc,
    this._permissionStatusSvc,
  );

  // ── Estado público ────────────────────────────────────────────
  MonitoringState _state = MonitoringState.sinPermisos;
  MonitoringState get state => _state;

  final StreamController<MonitoringState> _stateCtrl =
      StreamController<MonitoringState>.broadcast();

  /// Stream que emite cada cambio de [MonitoringState].
  Stream<MonitoringState> get stateStream => _stateCtrl.stream;

  // ── Datos de telemetría (expuestos a la UI) ───────────────────
  /// Distancia actual al vehículo de emergencia más cercano (metros).
  double? distanciaActual;

  /// Radio de alerta activo calculado por el motor de geofencing (metros).
  double? radioActual;

  // ── Estado interno ────────────────────────────────────────────
  /// Última posición GPS del conductor particular (solo en memoria, R7.1).
  LocationModel? _particularLocation;

  /// Muestras de distancia para el cálculo de tendencia (últimas 5).
  final List<double> _distanciasMuestras = [];
  static const int _maxMuestras = 5;

  /// Indica si ya se disparó una alerta para la emergencia activa.
  bool _yaAlertado = false;

  /// ID del vehículo de emergencia al que estamos suscritos actualmente.
  String? _activeVehicleId;

  /// Temporizador de seguridad: limpia la alerta si dejan de llegar
  /// actualizaciones válidas (evita que quede pegada por desconexión o borrado).
  Timer? _alertWatchdog;
  static const Duration _alertWatchdogTimeout = Duration(seconds: 6);

  // ── Suscripciones activas ─────────────────────────────────────
  StreamSubscription<Position>? _posSub;
  StreamSubscription<List<String>>? _emergencyIdsSub;
  StreamSubscription<GeofenceEvent>? _geofenceSub;

  // ── initialize ───────────────────────────────────────────────
  /// Evalúa el estado de permisos y establece el estado inicial.
  /// Permite iniciar monitoreo con ubicación en primer plano o para alertas
  /// globales en pantalla incluso mientras se completan permisos opcionales.
  Future<void> initialize() async {
    final readiness = await _permissionStatusSvc.evaluate();
    final canMonitor =
        readiness.locationRealtime == ItemStatus.ok || readiness.isReady;
    _setState(
      canMonitor ? MonitoringState.listo : MonitoringState.sinPermisos,
    );
    debugPrint('[MonitoringController] initialize() → $_state');
  }

  // ── startMonitoring ──────────────────────────────────────────
  /// Activa el GPS (si hay permisos de ubicación) y escucha emergencias activas.
  Future<void> startMonitoring() async {
    if (_state == MonitoringState.monitoreando ||
        _state == MonitoringState.alertando) {
      debugPrint('[MonitoringController] startMonitoring() ya activo');
      return;
    }

    // Suscribir siempre a las emergencias activas en RTDB / Firestore
    await _emergencyIdsSub?.cancel();
    _emergencyIdsSub = _geofenceSvc
        .watchActiveEmergencyVehicleIds()
        .listen(_onActiveEmergenciesChanged);

    // Arrancar stream GPS compartido si hay permiso de ubicación (el particular NO publica, R7.1)
    if (_state != MonitoringState.sinPermisos) {
      await _locationSvc.startStream();
      await _posSub?.cancel();
      _posSub = _locationSvc.positionStream.listen(_onPosition);
      _setState(MonitoringState.monitoreando);
    }

    debugPrint('[MonitoringController] Monitoreo iniciado');
  }

  // ── stopMonitoring ────────────────────────────────────────────
  /// Detiene el monitoreo, apaga el stream GPS nativo y cancela todas las suscripciones.
  void stopMonitoring() {
    _alertWatchdog?.cancel();
    _alertWatchdog = null;
    _activeVehicleId = null;
    _posSub?.cancel();
    _posSub = null;
    _geofenceSub?.cancel();
    _geofenceSub = null;
    _emergencyIdsSub?.cancel();
    _emergencyIdsSub = null;

    _locationSvc.stopStream();
    _notifSvc.cancelarAlertas();
    _distanciasMuestras.clear();
    _yaAlertado = false;
    distanciaActual = null;
    radioActual = null;

    if (_state != MonitoringState.sinPermisos) {
      _setState(MonitoringState.listo);
    }
    debugPrint('[MonitoringController] Monitoreo detenido');
  }

  // ── dispose ───────────────────────────────────────────────────
  /// Detiene el monitoreo y libera todos los recursos.
  void dispose() {
    stopMonitoring();
    if (!_stateCtrl.isClosed) {
      _stateCtrl.close();
    }
    debugPrint('[MonitoringController] disposed');
  }

  // ── Handlers privados ─────────────────────────────────────────

  /// Actualiza la posición del particular (solo en memoria, sin RTDB).
  void _onPosition(Position pos) {
    _particularLocation = LocationModel(
      id: 'particular_tmp',
      ownerId: 'particular',
      lat: pos.latitude,
      lng: pos.longitude,
      speedKmh: pos.speed * 3.6,
      heading: pos.heading,
      accuracy: pos.accuracy,
      timestamp: DateTime.now(),
    );
  }

  /// Reacciona a cambios en la lista de emergencias activas.
  void _onActiveEmergenciesChanged(List<String> vehicleIds) {
    if (vehicleIds.isEmpty) {
      _geofenceSub?.cancel();
      _geofenceSub = null;
      _activeVehicleId = null;
      _distanciasMuestras.clear();
      _clearAlertState();
      return;
    }

    // Priorizar alerta global de simulacro si existe; de lo contrario la primera activa.
    final vehicleId = vehicleIds.contains('simulacro_global')
        ? 'simulacro_global'
        : vehicleIds.first;

    // Evitar cancelar y re-suscribir en cada tick si seguimos el mismo vehículo.
    if (vehicleId == _activeVehicleId && _geofenceSub != null) {
      return;
    }

    _geofenceSub?.cancel();
    _geofenceSub = null;
    _distanciasMuestras.clear();
    _activeVehicleId = vehicleId;
    _suscribirGeofence(vehicleId);
  }

  /// Limpia completamente el estado de alerta, notificaciones y watchdog.
  void _clearAlertState() {
    _alertWatchdog?.cancel();
    _alertWatchdog = null;
    if (_state == MonitoringState.alertando || _yaAlertado) {
      _notifSvc.cancelarAlertas();
    }
    _yaAlertado = false;
    distanciaActual = null;
    radioActual = null;
    if (_state == MonitoringState.alertando) {
      _setState(MonitoringState.monitoreando, forceEmit: true);
      debugPrint('[MonitoringController] Alerta limpiada');
    }
  }

  /// Reinicia el watchdog de seguridad mientras haya una alerta activa.
  void _armAlertWatchdog() {
    _alertWatchdog?.cancel();
    _alertWatchdog = Timer(_alertWatchdogTimeout, () {
      debugPrint(
        '[MonitoringController] Watchdog: sin actualizaciones por '
        '${_alertWatchdogTimeout.inSeconds}s → limpiando alerta',
      );
      _clearAlertState();
    });
  }

  /// Suscribe al stream de geofence para el vehículo dado.
  void _suscribirGeofence(String vehicleId) {
    final particularLoc = _particularLocation ??
        LocationModel(
          id: 'stub',
          ownerId: 'particular',
          lat: 0,
          lng: 0,
          speedKmh: 0,
          timestamp: DateTime.fromMillisecondsSinceEpoch(0),
        );

    _geofenceSub = _geofenceSvc
        .watchGeofence(
          emergencyVehicleId: vehicleId,
          particularLocation: particularLoc,
        )
        .listen(_onGeofenceEvent);
  }

  /// Procesa cada evento de geofencing.
  void _onGeofenceEvent(GeofenceEvent event) {
    // Si la emergencia desapareció o el dato quedó obsoleto, limpiar de inmediato
    if (event.emergencyLocation == null) {
      _clearAlertState();
      return;
    }

    final isBroadcastSim =
        event.emergencyLocation!.id.startsWith('broadcast_sim_');

    // Guard: para emergencias normales, esperar posición real del conductor;
    // para simulacro global (broadcast), alertar a cualquier usuario conectado
    // aunque esté bajo techo sin fix GPS o en otras coordenadas.
    if (!isBroadcastSim && _particularLocation == null) return;

    // Si es emergencia real y el conductor ya tiene nueva posición en memoria,
    // recalcular distancia y radio con la posición más reciente del particular.
    double distancia = event.distancia;
    double radio = event.radio;
    bool enRadio = event.enRadio;

    if (!isBroadcastSim &&
        _particularLocation != null &&
        event.emergencyLocation != null) {
      final emergLoc = event.emergencyLocation!;
      radio = GeofencingService.calcularRadioAlerta(
        velocidadEmergenciaKmh: emergLoc.speedKmh,
        velocidadParticularKmh: _particularLocation!.speedKmh > 0
            ? _particularLocation!.speedKmh
            : 40.0,
      );
      distancia = GeofencingService.distanciaMetros(
        lat1: emergLoc.lat,
        lng1: emergLoc.lng,
        lat2: _particularLocation!.lat,
        lng2: _particularLocation!.lng,
      );
      enRadio = distancia <= radio;
    }

    // Acumular muestra de distancia (máx. _maxMuestras)
    _distanciasMuestras.add(distancia);
    if (_distanciasMuestras.length > _maxMuestras) {
      _distanciasMuestras.removeAt(0);
    }

    // Actualizar telemetría pública
    distanciaActual = distancia;
    radioActual = radio;

    // Evaluar tendencia e histéresis
    final result = GeofencingService.evaluarProximidad(
      distancias: List<double>.from(_distanciasMuestras),
      umbral: radio,
      yaAlertado: _yaAlertado,
    );

    if (result.disparar) {
      _notifSvc.mostrarAlertaEmergencia(
        titulo: '🚨 Vía Libre — Emergencia cercana',
        cuerpo:
            'Vehículo de emergencia a ${distancia.toStringAsFixed(0)} m. '
            'Muévete a la derecha y cede el paso.',
      );
      _yaAlertado = true;
      _armAlertWatchdog();
      _setState(MonitoringState.alertando, forceEmit: true);
      debugPrint(
        '[MonitoringController] ALERTA → ${distancia.toStringAsFixed(0)} m '
        '/ radio ${radio.toStringAsFixed(0)} m',
      );
      return;
    }

    if (result.limpiar) {
      _clearAlertState();
      return;
    }

    // También manejar el caso simple (sin tendencia completa) cuando
    // el evento indica explícitamente que estamos dentro del radio y
    // todavía no teníamos suficientes muestras para la tendencia.
    if (enRadio && !_yaAlertado) {
      _notifSvc.mostrarAlertaEmergencia(
        titulo: '🚨 Vía Libre — Emergencia cercana',
        cuerpo:
            'Vehículo de emergencia a ${distancia.toStringAsFixed(0)} m. '
            'Muévete a la derecha y cede el paso.',
      );
      _yaAlertado = true;
      _armAlertWatchdog();
      _setState(MonitoringState.alertando, forceEmit: true);
    } else if (enRadio && _yaAlertado && _state == MonitoringState.alertando) {
      // Emitir actualización de distancia para refrescar el AlertOverlay en tiempo real
      _armAlertWatchdog();
      _setState(MonitoringState.alertando, forceEmit: true);
    } else if (!enRadio && _state == MonitoringState.alertando) {
      _clearAlertState();
    }
  }

  // ── Helper: cambiar estado y emitir en stream ─────────────────
  void _setState(MonitoringState newState, {bool forceEmit = false}) {
    if (_state == newState && !forceEmit) return;
    _state = newState;
    if (!_stateCtrl.isClosed) {
      _stateCtrl.add(_state);
    }
  }
}
