import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../providers/auth_provider.dart';
import '../providers/dev_settings_provider.dart';
import 'network/api_client.dart';

/// Cómo se ve la app para el usuario actual (`GET /api/relay/perfil`).
///
/// - [grabaciones]: su hogar va por Oracle (video en vivo sin IA) y tiene la
///   pestaña Grabaciones.
/// - [soloVideo]: modo simple para la familia. Solo Cámara, Grabaciones y lo
///   básico de Ajustes; se esconde todo lo que depende de la IA (Inicio,
///   Historial, rostros, zonas, alertas, agregar cámaras…). El código sigue ahí:
///   un administrador nunca lo tiene, salvo al usar «Vista previa de rol»
///   (Herramientas de desarrollador) para ver la app como la ve su familia.
///
/// Singleton porque el router (que se crea antes que el árbol de widgets) y la
/// barra de pestañas lo leen. El último valor se guarda por usuario para que al
/// abrir la app no se vea un instante la versión completa.
class ModoApp extends ChangeNotifier {
  ModoApp._();
  static final ModoApp instance = ModoApp._();

  static const _almacen = FlutterSecureStorage();

  ApiClient? _api;
  AuthProvider? _auth;
  DevSettingsProvider? _dev;
  String? _usuario;
  bool _soloVideoServidor = false;
  bool _grabaciones = false;
  AppLifecycleListener? _ciclo;

  bool get grabaciones => _grabaciones;

  bool get soloVideo =>
      _soloVideoServidor || (_grabaciones && (_dev?.isPreviewing(_auth?.user) ?? false));

  void conectar(ApiClient api, AuthProvider auth, DevSettingsProvider dev) {
    _api = api;
    _auth = auth;
    _dev = dev;
    auth.addListener(_alCambiarSesion);
    dev.addListener(notifyListeners);
    // Si un admin pasa el hogar a Oracle (o lo devuelve), se nota al volver a la app.
    _ciclo ??= AppLifecycleListener(onResume: () => unawaited(recargar()));
    _alCambiarSesion();
  }

  Future<void> _alCambiarSesion() async {
    final auth = _auth;
    final id = auth?.user?.id;
    if (auth == null || !auth.isAuthenticated || id == null) {
      if (_usuario != null) {
        _usuario = null;
        _poner(false, false);
      }
      return;
    }
    if (id == _usuario) return;
    _usuario = id;
    try {
      final guardado = await _almacen.read(key: 'modo_app_$id');
      if (guardado != null && _usuario == id) {
        final m = jsonDecode(guardado) as Map<String, dynamic>;
        _poner(m['soloVideo'] == true, m['grabaciones'] == true);
      }
    } catch (_) {/* sin caché: se espera al servidor */}
    await recargar();
  }

  /// Vuelve a preguntar al backend (al abrir la app o volver a ella).
  Future<void> recargar() async {
    final api = _api;
    final id = _usuario;
    if (api == null || id == null) return;
    try {
      final r = await api.get<Map<String, dynamic>>('/api/relay/perfil');
      if (_usuario != id) return;
      _poner(r['soloVideo'] == true, r['grabaciones'] == true);
      unawaited(_almacen.write(
          key: 'modo_app_$id',
          value: jsonEncode({'soloVideo': _soloVideoServidor, 'grabaciones': _grabaciones})));
    } catch (_) {
      // Backend viejo (sin /perfil) o sin red: se queda como estaba.
    }
  }

  void _poner(bool soloVideo, bool grabaciones) {
    if (soloVideo == _soloVideoServidor && grabaciones == _grabaciones) return;
    _soloVideoServidor = soloVideo;
    _grabaciones = grabaciones;
    notifyListeners();
  }

  @visibleForTesting
  void ponerParaPruebas({required bool soloVideo, required bool grabaciones}) =>
      _poner(soloVideo, grabaciones);
}
