import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';

/// La grabadora de audio de pruebas solo existe en el build interno (y en
/// debug): el de tienda no trae ni el permiso ni el servicio
/// (android/app/src/store) y no muestra el botón.
const bool kGrabadoraAudio = !kReleaseMode || bool.fromEnvironment('VIGISHIELD_INTERNO');

/// Prueba interna: graba el micrófono a un .m4a en la carpeta de la app y sigue
/// con la app minimizada. Solo se ofrece en Herramientas de desarrollador.
/// El trabajo lo hace el código nativo (GrabadoraAudio.kt / AppDelegate.swift).
class GrabadoraAudio {
  static const _canal = MethodChannel('vigishield/grabadora');

  /// Empieza a grabar. Devuelve la ruta del archivo; lanza si no hay permiso.
  /// [maxSegundos] la detiene sola al llegar a ese tiempo (solo iPhone); null = sin límite.
  static Future<String?> iniciar({int? maxSegundos}) async {
    // En iPhone lo pide el código nativo (permission_handler solo tiene activada
    // la cámara en el Podfile y daría «denegado» siempre).
    if (defaultTargetPlatform == TargetPlatform.android) {
      final p = await Permission.microphone.request();
      if (!p.isGranted) throw PlatformException(code: 'sin_permiso', message: 'Sin permiso de micrófono');
    }
    return _canal.invokeMethod<String>('iniciar', maxSegundos == null ? null : {'maxSegundos': maxSegundos});
  }

  static Future<String?> detener() => _canal.invokeMethod<String>('detener');

  /// {grabando, ruta, desdeMs, error} y, en iPhone, maxSegundos. El servicio sigue aunque se cierre la
  /// pantalla, así que al volver se pregunta el estado real.
  static Future<Map<String, dynamic>> estado() async {
    final r = await _canal.invokeMapMethod<String, dynamic>('estado');
    return r ?? const {};
  }
}
