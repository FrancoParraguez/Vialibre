// lib/screens/particular/home_screen.dart
// Pantalla principal del conductor particular.
// Muestra el mapa en tiempo real y el overlay de alerta hands-free cuando
// el conductor entra en el radio de un vehículo de emergencia activo.

import 'dart:async';
import 'dart:io' show exit;
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show SystemNavigator;
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';
import 'package:geolocator/geolocator.dart';
import '../../core/constants.dart';
import '../../core/theme/app_colors.dart';
import '../../services/auth_service.dart';
import '../../services/location_service.dart';
import '../../services/geofencing_service.dart';
import '../../services/notification_service.dart';
import '../../services/alert_sound_service.dart';
import '../../services/monitoring_controller.dart';
import '../../services/permission_status_service.dart';
import '../../services/permission_service.dart';
import '../../services/readiness_state.dart';
import '../../models/user_model.dart';
import '../../models/location_model.dart';
import '../../widgets/alert_overlay.dart';
import '../../widgets/permission_status_panel.dart';
import 'package:go_router/go_router.dart';

class HomeParticularScreen extends StatefulWidget {
  const HomeParticularScreen({super.key});

  @override
  State<HomeParticularScreen> createState() => _HomeParticularScreenState();
}

class _HomeParticularScreenState extends State<HomeParticularScreen>
    with WidgetsBindingObserver {
  final _authSvc     = AuthService();
  final _locationSvc = LocationService();
  final _geofenceSvc = GeofencingService();
  final _notifSvc    = NotificationService();
  final _alertSoundSvc = AlertSoundService();

  // ── Nuevos: MonitoringController y PermissionStatusService ────
  late final MonitoringController _monitoringCtrl;
  late final PermissionStatusService _permissionStatusSvc;

  ReadinessState _readiness = ReadinessState.unknown;
  StreamSubscription<ReadinessState>? _readinessSub;

  // ── Mapa ──────────────────────────────────────────────────────
  GoogleMapController? _mapCtrl;
  UserModel? _user;

  LatLng?  _miUbicacion;
  double   _miVelocidadKmh = 0;

  // ── Estado de alerta (alimentado por MonitoringController) ────
  bool    _alertaActiva = false;
  bool    _appTerminated = false;
  double? _distanciaAlerta;
  double? _radioAlerta;
  AlertLevel _nivelAlerta = AlertLevel.anticipation;

  final Map<String, Marker> _markers = {};

  // Suscripción al stream de marcadores de emergencia en el mapa
  StreamSubscription<GeofenceEvent>? _geofenceSub;
  StreamSubscription<List<String>>?  _emergencyIdsSub;

  // Suscripción al stream de estados del MonitoringController
  StreamSubscription<MonitoringState>? _monitoringStateSub;

  // Suscripción al positionStream para actualizar la cámara del mapa
  StreamSubscription<Position>? _mapPosSub;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _permissionStatusSvc = PermissionStatusService();
    _monitoringCtrl = MonitoringController(
      _locationSvc,
      _geofenceSvc,
      _notifSvc,
      _permissionStatusSvc,
    );
    _init();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.detached) {
      // Al cerrar la tarea desde el sistema operativo, apagar todos los servicios y GPS
      _shutdownAllProcesses();
    }
  }

  Future<void> _init() async {
    try {
      await _notifSvc.initialize();
    } catch (_) {
      // Ignorar si FCM no está disponible en el entorno web actual
    }

    if (_authSvc.isRegisteredUser) {
      try {
        final firebaseUser = _authSvc.currentUser!;
        final loadedUser = await _authSvc.getUserById(firebaseUser.uid);
        if (mounted) {
          setState(() => _user = loadedUser);
        }
        await _notifSvc.saveTokenToFirestore(loadedUser.uid);
      } catch (_) {
        // Continuar en modo invitado si falla la carga de perfil
      }
    } else {
      // Autenticación anónima transparente para proteger lecturas de RTDB
      // sin obligar al conductor particular a iniciar sesión.
      await _authSvc.ensureAnonymousSession();
    }

    // Escuchar cambios de readiness para actualizar la UI y activar GPS cuando se conceda
    _readinessSub = _permissionStatusSvc.readinessStream.listen((s) async {
      if (mounted) setState(() => _readiness = s);
      if (s.locationRealtime == ItemStatus.ok &&
          _monitoringCtrl.state == MonitoringState.sinPermisos) {
        await _monitoringCtrl.initialize();
        await _monitoringCtrl.startMonitoring();
      }
    });
    _permissionStatusSvc.startWatching();

    // Evaluar estado inicial de permisos y arrancar el controlador de monitoreo
    final initialReadiness = await _permissionStatusSvc.evaluate();
    if (mounted) setState(() => _readiness = initialReadiness);
    await _monitoringCtrl.initialize();

    // Escuchar cambios de estado del monitoreo para refrescar la UI
    _monitoringStateSub = _monitoringCtrl.stateStream.listen(_onMonitoringState);

    // Suscribir al stream GPS solo para mover la cámara del mapa
    // (el MonitoringController ya maneja la lógica de geofencing)
    _mapPosSub = _locationSvc.positionStream.listen((pos) {
      final latLng = LatLng(pos.latitude, pos.longitude);
      if (mounted) {
        setState(() {
          _miUbicacion    = latLng;
          _miVelocidadKmh = pos.speed * 3.6;
        });
        _mapCtrl?.animateCamera(CameraUpdate.newLatLng(latLng));
      }
    });

    // Suscribir al stream de emergencias para mostrar marcadores en el mapa
    _emergencyIdsSub = _geofenceSvc
        .watchActiveEmergencyVehicleIds()
        .listen(_onActiveEmergenciesChanged);

    // Arrancar siempre el monitoreo para escuchar emergencias activas y alertas globales
    await _monitoringCtrl.startMonitoring();
  }

  // ── Reacciona a cambios de estado del MonitoringController ────
  void _onMonitoringState(MonitoringState monState) {
    if (!mounted) return;
    setState(() {
      switch (monState) {
        case MonitoringState.alertando:
          _alertaActiva    = true;
          _distanciaAlerta = _monitoringCtrl.distanciaActual;
          _radioAlerta     = _monitoringCtrl.radioActual;
          final esCritico  = _distanciaAlerta != null &&
              _radioAlerta != null &&
              _distanciaAlerta! <= _radioAlerta! * 0.3;
          _nivelAlerta = esCritico ? AlertLevel.critical : AlertLevel.anticipation;
          // Inicia aviso sonoro suave e intermitente cada 3s (sin vibración)
          _alertSoundSvc.start(intervaloSegundos: 3);

        case MonitoringState.monitoreando:
        case MonitoringState.listo:
        case MonitoringState.sinPermisos:
          _alertaActiva    = false;
          _distanciaAlerta = null;
          _radioAlerta     = null;
          _nivelAlerta     = AlertLevel.anticipation;
          // Detiene el aviso sonoro inmediatamente al salir del radio
          _alertSoundSvc.stop();
      }
    });
  }

  // ── Markers de emergencia en el mapa (visual únicamente) ──────
  void _onActiveEmergenciesChanged(List<String> vehicleIds) {
    _geofenceSub?.cancel();
    if (vehicleIds.isEmpty) {
      if (mounted) {
        setState(() => _markers.removeWhere((k, _) => k.startsWith('emergency_')));
      }
      return;
    }

    final vehicleId = vehicleIds.contains('simulacro_global')
        ? 'simulacro_global'
        : vehicleIds.first;

    final particularLoc = LocationModel(
      id: 'map_tmp',
      ownerId: _user?.uid ?? '',
      lat: _miUbicacion?.latitude ?? -33.0472,
      lng: _miUbicacion?.longitude ?? -71.6127,
      speedKmh: _miVelocidadKmh,
      timestamp: DateTime.now(),
    );

    _geofenceSub = _geofenceSvc
        .watchGeofence(
          emergencyVehicleId: vehicleId,
          particularLocation: particularLoc,
        )
        .listen(_onGeofenceMarker);
  }

  /// Solo actualiza el marcador del mapa — no dispara alertas (eso lo hace el controller).
  void _onGeofenceMarker(GeofenceEvent event) {
    if (!mounted) return;
    if (event.emergencyLocation != null) {
      final loc      = event.emergencyLocation!;
      final markerId = MarkerId('emergency_${loc.ownerId}');
      final marker   = Marker(
        markerId: markerId,
        position: LatLng(loc.lat, loc.lng),
        icon: BitmapDescriptor.defaultMarkerWithHue(BitmapDescriptor.hueRed),
        infoWindow: const InfoWindow(title: '🚨 Emergencia activa'),
      );
      setState(() => _markers[markerId.value] = marker);
    }
  }

  // ── Solicitar permisos faltantes ──────────────────────────────
  Future<void> _requestMissingPermissions() async {
    if (!mounted) return;
    final permSvc = PermissionService();
    final result = await permSvc.requestAllPermissions(context);

    if (!mounted) return;
    switch (result) {
      case PermissionResult.granted:
        // Actualizar estado del panel de inmediato y arrancar monitoreo
        final newReadiness = await _permissionStatusSvc.evaluate();
        if (mounted) {
          setState(() => _readiness = newReadiness);
        }
        await _monitoringCtrl.initialize();
        if (_monitoringCtrl.state == MonitoringState.listo) {
          await _monitoringCtrl.startMonitoring();
        }

      case PermissionResult.locationGrantedNotificationsDenied:
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Ubicación concedida. Activa las notificaciones para alertas hands-free.'),
          ),
        );
        final newReadiness = await _permissionStatusSvc.evaluate();
        if (mounted) {
          setState(() => _readiness = newReadiness);
        }
        await _monitoringCtrl.initialize();
        if (_monitoringCtrl.state == MonitoringState.listo) {
          await _monitoringCtrl.startMonitoring();
        }

      case PermissionResult.locationServiceDisabled:
        await Geolocator.openLocationSettings();

      case PermissionResult.locationPermanentlyDenied:
        if (mounted) {
          showDialog<void>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: const Text('Permiso de ubicación bloqueado'),
              content: const Text(
                'Habilita el permiso de ubicación en el ícono de permisos junto a la barra de direcciones del navegador o en Configuración > Permisos.',
              ),
              actions: [
                ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    minimumSize: const Size(0, 44),
                  ),
                  onPressed: () async {
                    Navigator.pop(ctx);
                    try {
                      await permSvc.openAppSettings();
                    } catch (_) {}
                  },
                  child: const Text('Entendido'),
                ),
              ],
            ),
          );
        }

      case PermissionResult.locationDenied:
        break; // usuario canceló el pre-prompt
    }
  }

  // ── Logout ────────────────────────────────────────────────────
  Future<void> _logout() async {
    await _authSvc.signOut();
    await _authSvc.ensureAnonymousSession();
    if (mounted) {
      setState(() => _user = null);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Sesión cerrada. Continúas recibiendo alertas en modo sin cuenta.'),
        ),
      );
    }
  }

  // ── Cierre total de servicios y procesos en segundo plano ─────
  Future<void> _shutdownAllProcesses() async {
    await _readinessSub?.cancel();
    _readinessSub = null;
    await _monitoringStateSub?.cancel();
    _monitoringStateSub = null;
    await _mapPosSub?.cancel();
    _mapPosSub = null;
    await _geofenceSub?.cancel();
    _geofenceSub = null;
    await _emergencyIdsSub?.cancel();
    _emergencyIdsSub = null;

    _permissionStatusSvc.stopWatching();
    _monitoringCtrl.stopMonitoring();
    _alertSoundSvc.stop();
    await _locationSvc.stopStream();
    await _notifSvc.cancelarAlertas();

    if (!kIsWeb) {
      try {
        await FlutterForegroundTask.stopService();
      } catch (_) {}
    }
  }

  Future<void> _confirmAndExitApp() async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Finalizar aplicación'),
        content: const Text(
          '¿Deseas cerrar Vía Libre por completo?\n\n'
          'Se detendrán el GPS, las alertas y todos los procesos en segundo plano para no consumir batería.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancelar'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: AppColors.error,
              foregroundColor: AppColors.onPrimary,
              minimumSize: const Size(0, 44),
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Finalizar y salir'),
          ),
        ],
      ),
    );

    if (confirm != true) return;

    await _shutdownAllProcesses();

    if (!kIsWeb) {
      await SystemNavigator.pop();
      exit(0);
    } else if (mounted) {
      setState(() {
        _alertaActiva = false;
        _miVelocidadKmh = 0;
        _appTerminated = true;
      });
    }
  }

  // ── Build ─────────────────────────────────────────────────────
  @override
  Widget build(BuildContext context) {
    final tt = Theme.of(context).textTheme;

    if (_appTerminated) {
      return Scaffold(
        backgroundColor: AppColors.background,
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 400),
              child: Card(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(
                        Icons.power_settings_new,
                        size: 56,
                        color: AppColors.textSecondary,
                      ),
                      const SizedBox(height: 16),
                      Text(
                        'Aplicación finalizada',
                        style: tt.titleLarge,
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 8),
                      Text(
                        'El GPS, el monitoreo en segundo plano y las conexiones en tiempo real han sido detenidos por completo.',
                        style: tt.bodyMedium,
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 24),
                      FilledButton.icon(
                        onPressed: () {
                          setState(() => _appTerminated = false);
                          _init();
                        },
                        icon: const Icon(Icons.refresh),
                        label: const Text('Volver a iniciar monitoreo'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    final initialPos = _miUbicacion ?? const LatLng(-33.0472, -71.6127);

    final appBarBg = _alertaActiva ? _nivelAlerta.color  : AppColors.background;
    final appBarFg = _alertaActiva ? _nivelAlerta.onColor : AppColors.primary;

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          _confirmAndExitApp();
        }
      },
      child: Scaffold(
        appBar: AppBar(
          backgroundColor: appBarBg,
          foregroundColor: appBarFg,
          surfaceTintColor: Colors.transparent,
          elevation: 0,
          title: Text(
            _alertaActiva
                ? (_nivelAlerta == AlertLevel.critical
                    ? '🚨 EMERGENCIA INMINENTE'
                    : '⚠️ EMERGENCIA CERCANA')
                : AppConstants.appName,
            style: TextStyle(
              fontWeight: _alertaActiva ? FontWeight.w900 : FontWeight.w600,
              color: appBarFg,
            ),
          ),
          actions: [
            if (_miVelocidadKmh > 0)
              Center(
                child: Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: Chip(
                    label: Text(
                      '${_miVelocidadKmh.toStringAsFixed(0)} km/h',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: appBarFg,
                      ),
                    ),
                    backgroundColor: appBarFg.withValues(alpha: 0.15),
                  ),
                ),
              ),
            if (_user == null)
              Padding(
                padding: const EdgeInsets.only(right: 4),
                child: TextButton.icon(
                  onPressed: () => context.go(AppConstants.routeLogin),
                  icon: Icon(Icons.login, size: 18, color: appBarFg),
                  label: Text(
                    'Iniciar sesión',
                    style: TextStyle(
                      color: appBarFg,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              )
            else
              IconButton(
                icon: const Icon(Icons.logout),
                color: appBarFg,
                tooltip: 'Cerrar sesión (${_user!.nombre})',
                onPressed: _logout,
              ),
            IconButton(
              icon: const Icon(Icons.power_settings_new),
              color: _alertaActiva ? appBarFg : AppColors.error,
              tooltip: 'Finalizar y cerrar aplicación',
              onPressed: _confirmAndExitApp,
            ),
          ],
        ),
        body: Stack(
          children: [
            GoogleMap(
              onMapCreated: (ctrl) => _mapCtrl = ctrl,
              initialCameraPosition: CameraPosition(target: initialPos, zoom: 15),
              myLocationEnabled: true,
              myLocationButtonEnabled: true,
              zoomControlsEnabled: false,
              markers: Set<Marker>.of(_markers.values),
            ),

            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: IgnorePointer(
                ignoring: !_alertaActiva,
                child: AlertOverlay(
                  activo: _alertaActiva,
                  nivel: _nivelAlerta,
                  distanciaMetros: _distanciaAlerta,
                  radioMetros: _radioAlerta,
                ),
              ),
            ),

            // Panel de estado de permisos — siempre visible en la parte inferior
            Positioned(
              bottom: 80,
              left: 16,
              right: 16,
              child: PermissionStatusPanel(
                readiness: _readiness,
                onRequestPermissions: _requestMissingPermissions,
              ),
            ),

            Positioned(
              bottom: 16,
              left: 16,
              right: 16,
              child: _buildStatusCard(tt),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildStatusCard(TextTheme tt) {
    final dotColor  = _alertaActiva ? _nivelAlerta.color : AppColors.primary;
    final iconColor = _alertaActiva ? _nivelAlerta.color : AppColors.primary;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Row(
          children: [
            Container(
              width: 12, height: 12,
              decoration: BoxDecoration(color: dotColor, shape: BoxShape.circle),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    _alertaActiva ? 'Alerta activa — Muévete a la derecha' : 'Sin emergencias cercanas',
                    style: tt.titleMedium?.copyWith(
                      fontWeight: _alertaActiva ? FontWeight.w800 : null,
                    ),
                  ),
                  Text(
                    _alertaActiva
                        ? 'Oríllate a la derecha y cede el paso al vehículo de emergencia'
                        : 'Vigilancia en tiempo real activada',
                    style: tt.bodyMedium,
                  ),
                ],
              ),
            ),
            Icon(
              _alertaActiva ? _nivelAlerta.icon : Icons.check_circle_outline,
              color: iconColor,
            ),
          ],
        ),
      ),
    );
  }

  // ── dispose ───────────────────────────────────────────────────
  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _readinessSub?.cancel();
    _monitoringStateSub?.cancel();
    _mapPosSub?.cancel();
    _geofenceSub?.cancel();
    _emergencyIdsSub?.cancel();
    _permissionStatusSvc.stopWatching();
    _alertSoundSvc.dispose();
    _monitoringCtrl.dispose();
    _locationSvc.dispose();
    super.dispose();
  }
}
