// lib/services/alert_sound_service.dart
// Servicio de sonido de alerta sutil e intermitente para el conductor particular.
// Emite un aviso sonoro (chime) suave a intervalos regulares mientras la alerta
// está activa, sin sobresaltar ni vibrar, diseñado para captar la atención de
// forma segura al volante.

import 'dart:async';
import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';

class AlertSoundService {
  AudioPlayer? _player;
  Timer? _intervalTimer;
  bool _isActive = false;

  /// Retorna si el servicio de sonido está activo actualmente.
  bool get isActive => _isActive;

  /// Inicializa el reproductor y configura el contexto de audio
  /// (modo navegación: atenúa suavemente otras fuentes de audio como radio/música).
  Future<void> _ensureInitialized() async {
    if (_player != null) return;
    try {
      _player = AudioPlayer();
      await _player!.setVolume(0.55); // Volumen moderado, no alarmante
      await _player!.setReleaseMode(ReleaseMode.stop);

      if (!kIsWeb) {
        await AudioPlayer.global.setAudioContext(
          AudioContext(
            android: const AudioContextAndroid(
              isSpeakerphoneOn: true,
              stayAwake: true,
              contentType: AndroidContentType.sonification,
              usageType: AndroidUsageType.assistanceNavigationGuidance,
              audioFocus: AndroidAudioFocus.gainTransientMayDuck,
            ),
            iOS: AudioContextIOS(
              category: AVAudioSessionCategory.ambient,
              options: const {AVAudioSessionOptions.mixWithOthers},
            ),
          ),
        );
      }
    } catch (e) {
      debugPrint('[AlertSoundService] Inicialización de audio omitida: $e');
    }
  }

  /// Inicia el sonido intermitente. Emite un chime inmediato y luego
  /// lo repite cada [intervaloSegundos] (por defecto 3 s) mientras continúe activa.
  void start({int intervaloSegundos = 3}) {
    if (_isActive) return;
    _isActive = true;

    // Primer chime inmediato
    _playChime();

    // Repetición intermitente periódica
    _intervalTimer?.cancel();
    _intervalTimer = Timer.periodic(
      Duration(seconds: intervaloSegundos),
      (_) {
        if (_isActive) {
          _playChime();
        }
      },
    );
  }

  /// Reproduce un solo ciclo del chime sutil.
  Future<void> _playChime() async {
    try {
      await _ensureInitialized();
      if (_player != null && _isActive) {
        await _player!.stop();
        await _player!.play(AssetSource('sounds/chime.wav'));
      }
    } catch (e) {
      debugPrint('[AlertSoundService] Reproducción de chime: $e');
    }
  }

  /// Detiene inmediatamente el sonido intermitente y el temporizador.
  void stop() {
    _isActive = false;
    _intervalTimer?.cancel();
    _intervalTimer = null;
    try {
      _player?.stop();
    } catch (_) {}
  }

  /// Libera los recursos del reproductor.
  void dispose() {
    stop();
    _player?.dispose();
    _player = null;
  }
}
