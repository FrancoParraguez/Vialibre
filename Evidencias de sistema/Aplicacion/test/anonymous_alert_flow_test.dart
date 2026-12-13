// test/anonymous_alert_flow_test.dart
// Prueba automatizada del flujo completo de un conductor particular (modo anónimo / sin cuenta):
//   1. Evaluación de permisos -> MonitoringState.listo
//   2. Inicio de monitoreo local (GPS solo en memoria, sin subir ubicación a Firebase — R7.1)
//   3. Detección de emergencia activa en RTDB y cálculo de radio dinámico
//   4. Disparo de alerta hands-free al acercarse dentro del radio (MonitoringState.alertando)
//   5. Retención por histéresis (1.2x) y limpieza automática al alejarse o terminar la emergencia

import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:via_libre/models/location_model.dart';
import 'package:via_libre/services/geofencing_service.dart';
import 'package:via_libre/services/location_service.dart';
import 'package:via_libre/services/monitoring_controller.dart';
import 'package:via_libre/services/notification_service.dart';
import 'package:via_libre/services/permission_status_service.dart';
import 'package:via_libre/services/readiness_state.dart';

// ── Fakes controlables para simular GPS, RTDB y Notificaciones sin hardware ──

class FakeLocationService implements LocationService {
  final StreamController<Position> _posCtrl =
      StreamController<Position>.broadcast();

  bool streamStarted = false;
  bool publishedToRtdb = false;

  @override
  Stream<Position> get positionStream => _posCtrl.stream;

  void emitPosition({
    required double lat,
    required double lng,
    double speedKmh = 40.0,
  }) {
    _posCtrl.add(
      Position(
        latitude: lat,
        longitude: lng,
        timestamp: DateTime.now(),
        accuracy: 5.0,
        altitude: 0.0,
        altitudeAccuracy: 0.0,
        heading: 0.0,
        headingAccuracy: 0.0,
        speed: speedKmh / 3.6,
        speedAccuracy: 0.5,
      ),
    );
  }

  @override
  Future<void> startStream({bool enableBackground = false}) async {
    streamStarted = true;
  }

  @override
  Future<void> stopStream() async {
    streamStarted = false;
  }

  @override
  Future<void> startPublishingLocation(String ownerId) async {
    publishedToRtdb = true;
  }

  @override
  void stopPublishingLocation(String ownerId) {}

  @override
  void dispose() {
    _posCtrl.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeGeofencingService implements GeofencingService {
  final StreamController<List<String>> _activeIdsCtrl =
      StreamController<List<String>>.broadcast();
  final StreamController<GeofenceEvent> _geofenceCtrl =
      StreamController<GeofenceEvent>.broadcast();

  @override
  Stream<List<String>> watchActiveEmergencyVehicleIds() =>
      _activeIdsCtrl.stream;

  @override
  Stream<GeofenceEvent> watchGeofence({
    required String emergencyVehicleId,
    required LocationModel particularLocation,
  }) =>
      _geofenceCtrl.stream;

  void emitActiveEmergencies(List<String> ids) => _activeIdsCtrl.add(ids);

  void emitEmergencyTick({
    required double particularLat,
    required double particularLng,
    required double particularSpeedKmh,
    required double emergencyLat,
    required double emergencyLng,
    required double emergencySpeedKmh,
  }) {
    final radio = GeofencingService.calcularRadioAlerta(
      velocidadEmergenciaKmh: emergencySpeedKmh,
      velocidadParticularKmh: particularSpeedKmh,
    );
    final distancia = GeofencingService.distanciaMetros(
      lat1: emergencyLat,
      lng1: emergencyLng,
      lat2: particularLat,
      lng2: particularLng,
    );
    _geofenceCtrl.add(
      GeofenceEvent(
        enRadio: distancia <= radio,
        radio: radio,
        distancia: distancia,
        emergencyLocation: LocationModel(
          id: 'emerg_1',
          ownerId: 'driver_emerg_1',
          lat: emergencyLat,
          lng: emergencyLng,
          speedKmh: emergencySpeedKmh,
          accuracy: 5.0,
          timestamp: DateTime.now(),
        ),
      ),
    );
  }

  void emitBroadcastTick({
    required double simulatedDistance,
    double emergencyLat = -33.0472,
    double emergencyLng = -71.6127,
  }) {
    const simRadio = 400.0;
    _geofenceCtrl.add(
      GeofenceEvent(
        enRadio: simulatedDistance <= simRadio,
        radio: simRadio,
        distancia: simulatedDistance,
        emergencyLocation: LocationModel(
          id: 'broadcast_sim_${simulatedDistance.toStringAsFixed(0)}',
          ownerId: 'simulacro_global',
          lat: emergencyLat,
          lng: emergencyLng,
          speedKmh: 95.0,
          accuracy: 5.0,
          timestamp: DateTime.now(),
        ),
      ),
    );
  }

  void dispose() {
    _activeIdsCtrl.close();
    _geofenceCtrl.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeNotificationService implements NotificationService {
  int alertasMostradas = 0;
  int alertasCanceladas = 0;
  String? ultimoTitulo;
  String? ultimoCuerpo;

  @override
  Future<void> mostrarAlertaEmergencia({
    required String titulo,
    required String cuerpo,
  }) async {
    alertasMostradas++;
    ultimoTitulo = titulo;
    ultimoCuerpo = cuerpo;
  }

  @override
  Future<void> cancelarAlertas() async {
    alertasCanceladas++;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakePermissionStatusService implements PermissionStatusService {
  ReadinessState currentReadiness = const ReadinessState(
    locationRealtime: ItemStatus.ok,
    backgroundExec: ItemStatus.ok,
    notifications: ItemStatus.ok,
  );

  @override
  Future<ReadinessState> evaluate() async => currentReadiness;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  group('Flujo E2E — Usuario Anónimo y Recepción de Alerta de Emergencia', () {
    late FakeLocationService locationSvc;
    late FakeGeofencingService geofenceSvc;
    late FakeNotificationService notifSvc;
    late FakePermissionStatusService permSvc;
    late MonitoringController controller;

    setUp(() {
      locationSvc = FakeLocationService();
      geofenceSvc = FakeGeofencingService();
      notifSvc = FakeNotificationService();
      permSvc = FakePermissionStatusService();
      controller = MonitoringController(
        locationSvc,
        geofenceSvc,
        notifSvc,
        permSvc,
      );
    });

    tearDown(() {
      controller.dispose();
      locationSvc.dispose();
      geofenceSvc.dispose();
    });

    test(
        'Conductor anónimo inicia monitoreo sin subir su GPS (R7.1) y recibe alerta cuando ambulancia entra al radio',
        () async {
      // 1. Inicializar permisos -> pasa de sinPermisos a listo
      await controller.initialize();
      expect(controller.state, equals(MonitoringState.listo));

      // 2. Arrancar monitoreo -> activa GPS local pero NUNCA publica ubicación en RTDB
      await controller.startMonitoring();
      expect(controller.state, equals(MonitoringState.monitoreando));
      expect(locationSvc.streamStarted, isTrue);
      expect(
        locationSvc.publishedToRtdb,
        isFalse,
        reason: 'Privacidad R7.1: el conductor particular anónimo jamás sube su GPS',
      );

      // 3. El teléfono del conductor anónimo obtiene su posición en Valparaíso (-33.0470, -71.6120) a 40 km/h
      const double partLat = -33.0470;
      const double partLng = -71.6120;
      locationSvc.emitPosition(lat: partLat, lng: partLng, speedKmh: 40.0);
      await Future<void>.delayed(Duration.zero);

      // 4. Aparece una ambulancia activa en RTDB (active_emergencies/driver_emerg_1)
      geofenceSvc.emitActiveEmergencies(['driver_emerg_1']);
      await Future<void>.delayed(Duration.zero);

      // 5. Muestra 1: Ambulancia a ~450 m (fuera del radio de 333 m para Ve=80, Vc=40)
      geofenceSvc.emitEmergencyTick(
        particularLat: partLat,
        particularLng: partLng,
        particularSpeedKmh: 40.0,
        emergencyLat: -33.0430, // ~445 m al norte
        emergencyLng: partLng,
        emergencySpeedKmh: 80.0,
      );
      await Future<void>.delayed(Duration.zero);
      expect(controller.state, equals(MonitoringState.monitoreando));
      expect(notifSvc.alertasMostradas, equals(0));

      // 6. Muestra 2: Ambulancia se acerca a ~220 m (dentro del radio de 333.3 m y acercándose)
      geofenceSvc.emitEmergencyTick(
        particularLat: partLat,
        particularLng: partLng,
        particularSpeedKmh: 40.0,
        emergencyLat: -33.0450, // ~222 m
        emergencyLng: partLng,
        emergencySpeedKmh: 80.0,
      );
      await Future<void>.delayed(Duration.zero);

      // ¡Debe haberse disparado la alerta hands-free y cambiado el estado a alertando!
      expect(controller.state, equals(MonitoringState.alertando));
      expect(notifSvc.alertasMostradas, equals(1));
      expect(notifSvc.ultimoTitulo, contains('Emergencia cercana'));
      expect(controller.radioActual, closeTo(333.3, 1.0));
      expect(controller.distanciaActual, closeTo(222.0, 5.0));

      // 7. Muestra 3: Ambulancia se aleja a ~450 m (> 333.3 * 1.2 = 400 m de histéresis)
      geofenceSvc.emitEmergencyTick(
        particularLat: partLat,
        particularLng: partLng,
        particularSpeedKmh: 40.0,
        emergencyLat: -33.0511, // ~455 m
        emergencyLng: partLng,
        emergencySpeedKmh: 80.0,
      );
      await Future<void>.delayed(Duration.zero);

      // La alerta se limpia automáticamente al superar el margen de histéresis
      expect(controller.state, equals(MonitoringState.monitoreando));
      expect(notifSvc.alertasCanceladas, greaterThanOrEqualTo(1));
      expect(controller.distanciaActual, isNull);
    });
  });
}
