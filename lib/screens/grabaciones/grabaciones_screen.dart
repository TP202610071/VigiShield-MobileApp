import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:gal/gal.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:intl/intl.dart' show DateFormat;
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/i18n/app_localizations.dart';
import '../../core/network/api_client.dart';
import '../../core/orientation/orientacion_app.dart';
import '../../core/storage/auth_storage.dart';
import '../../core/theme/app_theme.dart';
import '../../data/models/camera_config_model.dart';
import '../../data/services/grabaciones_service.dart';
import '../../providers/camera_provider.dart';
import '../../widgets/vs_cargando.dart';

/// Pestaña Grabaciones: lo grabado 24/7 por el servidor de video de Oracle
/// (hasta 14 días).
///
/// - Elegir cámara y día; la línea de tiempo del día se arrastra bajo la
///   aguja central (como en los grabadores de seguridad) y al soltarla se
///   reproduce desde ahí. Las franjas de color son lo que hay grabado.
/// - Reproducir/pausar, ±10 s y ±1 min, velocidad (0,5× a 16×), sonido,
///   captura, pantalla completa e «Ir a una hora».
/// - «Fragmento»: de tal a tal hora, para verlo o guardarlo en el teléfono.
///
/// El servidor entrega el video en streaming desde la hora pedida y no permite
/// saltar dentro del archivo: un salto corto usa lo ya descargado y uno largo
/// vuelve a pedir el video desde la nueva hora. Al acabar un tramo (o caer en
/// un hueco, cuando la cámara se desconectó) sigue con el siguiente.
class GrabacionesScreen extends StatefulWidget {
  const GrabacionesScreen({super.key});

  @override
  State<GrabacionesScreen> createState() => _GrabacionesScreenState();
}

class _GrabacionesScreenState extends State<GrabacionesScreen> with WidgetsBindingObserver {
  static const _velocidades = [0.5, 1.0, 2.0, 4.0, 8.0, 16.0];
  static const _zooms = [40.0, 120.0, 480.0, 1920.0]; // px por hora
  static const _ventanaMax = Duration(hours: 1);

  late final GrabacionesService _servicio = GrabacionesService(context.read<ApiClient>());
  final Player _player = Player(configuration: const PlayerConfiguration(logLevel: MPVLogLevel.warn));
  late final VideoController _video = VideoController(_player);
  final ScrollController _scroll = ScrollController();

  Map<String, String> _cabeceras = const {};
  CameraConfigModel? _cam;
  ListaGrabaciones? _lista;
  String? _error;
  bool _cargandoLista = false;
  DateTime? _dia; // medianoche local
  DateTime? _cursor; // hora que se ve (o se verá al dar play)
  DateTime? _origen; // hora en la que empieza el video abierto ahora
  DateTime? _finFragmento;
  bool _abriendo = false;
  bool _arrastrando = false;
  bool _seguirAuto = false; // el próximo movimiento del scroll lo hizo la app
  double _velocidad = 1;
  bool _silencio = true;
  int _zoom = 1;
  bool _activa = true;
  Timer? _refresco;
  final List<StreamSubscription<dynamic>> _subs = [];

  bool get _en => context.l10n.localeCode == 'en';
  String _t(String es, String en) => _en ? en : es;

  List<CameraConfigModel> _camaras(CameraProvider p) =>
      p.cameras.where((c) => !c.isSample && c.sinIa && GrabacionesService.hostDe(c) != null).toList();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _player.setVolume(0);
    _subs.add(_player.stream.position.listen(_alAvanzar));
    _subs.add(_player.stream.completed.listen((fin) {
      if (fin) _alTerminarVentana();
    }));
    _subs.add(_player.stream.playing.listen((_) {
      if (mounted) setState(() {});
    }));
    _subs.add(_player.stream.error.listen((e) => debugPrint('[Grabaciones] mpv: $e')));
    WidgetsBinding.instance.addPostFrameCallback((_) => _iniciar());
  }

  Future<void> _iniciar() async {
    final token = await AuthStorage().getToken();
    if (token != null) _cabeceras = {'Authorization': 'Bearer $token'};
    if (!mounted) return;
    final prov = context.read<CameraProvider>();
    if (prov.cameras.isEmpty) await prov.fetchCameras();
    if (!mounted) return;
    final cams = _camaras(prov);
    if (cams.isNotEmpty) await _elegirCamara(cams.first);
    if (mounted) setState(() {});
    // Lo grabado crece: se vuelve a pedir la lista cada minuto mientras se ve.
    _refresco = Timer.periodic(const Duration(minutes: 1), (_) {
      if (_activa && _cam != null) _cargarLista(silencioso: true);
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // La pestaña sigue montada cuando no se ve: al ocultarla, pausa.
    final activa = TickerMode.of(context);
    if (activa == _activa) return;
    _activa = activa;
    if (!activa) {
      _player.pause();
    } else if (_cam != null) {
      _cargarLista(silencioso: true);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _player.pause();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _refresco?.cancel();
    for (final s in _subs) {
      s.cancel();
    }
    _player.dispose();
    _scroll.dispose();
    super.dispose();
  }

  // ── Datos ──────────────────────────────────────────────────────────────────

  Future<void> _elegirCamara(CameraConfigModel c) async {
    await _player.stop();
    setState(() {
      _cam = c;
      _lista = null;
      _origen = null;
      _finFragmento = null;
      _error = null;
    });
    await _cargarLista();
    final l = _lista;
    if (l == null || l.tramos.isEmpty) return;
    // Empieza en lo más reciente (un minuto antes del final), en pausa.
    final ultimo = l.ultima!;
    final inicio = ultimo.subtract(const Duration(minutes: 1));
    _irA(inicio.isBefore(l.tramos.last.inicio) ? l.tramos.last.inicio : inicio, reproducir: false);
  }

  Future<void> _cargarLista({bool silencioso = false}) async {
    final c = _cam;
    if (c == null) return;
    if (!silencioso) setState(() => _cargandoLista = true);
    try {
      final l = await _servicio.lista(c);
      if (!mounted || _cam?.id != c.id) return;
      setState(() {
        _lista = l;
        _error = null;
        _dia ??= l.dias.isEmpty ? null : l.dias.first;
      });
    } on ApiException catch (e) {
      if (mounted && !silencioso) setState(() => _error = e.message);
    } catch (_) {
      if (mounted && !silencioso) setState(() => _error = _t('No se pudo cargar', 'Could not load'));
    } finally {
      if (mounted && !silencioso) setState(() => _cargandoLista = false);
    }
  }

  // ── Reproducción ───────────────────────────────────────────────────────────

  DateTime? get _horaActual {
    final o = _origen;
    if (o == null) return _cursor;
    return o.add(_player.state.position);
  }

  /// Mueve el cursor a [t] (saltando huecos) y, si [reproducir], abre el video ahí.
  Future<void> _irA(DateTime t, {bool reproducir = true}) async {
    final l = _lista;
    if (l == null || l.tramos.isEmpty) return;
    var destino = t;
    if (destino.isBefore(l.primera!)) destino = l.primera!;
    final tramo = l.tramoEn(destino) ?? l.siguienteDesde(destino);
    if (tramo == null) {
      // Más allá de lo grabado: al final.
      destino = l.ultima!.subtract(const Duration(seconds: 5));
      if (destino.isBefore(l.tramos.last.inicio)) destino = l.tramos.last.inicio;
    } else if (!tramo.contiene(destino)) {
      destino = tramo.inicio;
    }
    setState(() {
      _cursor = destino;
      _cambiarDiaSiHaceFalta(destino);
    });
    _centrarEn(destino);
    if (reproducir) await _abrir(destino);
  }

  Future<void> _abrir(DateTime t) async {
    final c = _cam;
    final l = _lista;
    final host = c == null ? null : GrabacionesService.hostDe(c);
    if (c == null || l == null || host == null || l.clave.isEmpty) return;
    final tramo = l.tramoEn(t);
    // En el último tramo (el que sigue grabando) se pide la hora completa: el
    // servidor entrega lo que haya.
    var dur = tramo == null || identical(tramo, l.tramos.last) ? _ventanaMax : tramo.fin.difference(t);
    if (dur > _ventanaMax) dur = _ventanaMax;
    if (dur < const Duration(seconds: 1)) dur = const Duration(seconds: 1);
    setState(() {
      _abriendo = true;
      _origen = t;
      _cursor = t;
    });
    try {
      await _player.open(Media(GrabacionesService.urlVideo(host, l.clave, t, dur), httpHeaders: _cabeceras),
          play: true);
      await _player.setRate(_velocidad);
      await _player.setVolume(_silencio ? 0 : 100);
    } finally {
      if (mounted) setState(() => _abriendo = false);
    }
  }

  void _alAvanzar(Duration pos) {
    final o = _origen;
    if (!mounted || o == null || _abriendo) return;
    final ahora = o.add(pos);
    final fin = _finFragmento;
    if (fin != null && !ahora.isBefore(fin)) {
      _player.pause();
      _finFragmento = null;
      _aviso(_t('Fin del fragmento', 'End of clip'));
    }
    if (_arrastrando) return;
    _cursor = ahora;
    _cambiarDiaSiHaceFalta(ahora);
    _centrarEn(ahora);
    setState(() {});
  }

  /// Acabó lo que se pidió (fin del tramo o de la hora): sigue con lo próximo.
  Future<void> _alTerminarVentana() async {
    final o = _origen;
    if (o == null || !mounted || _abriendo) return;
    final siguiente = o.add(_player.state.duration > Duration.zero ? _player.state.duration : _player.state.position);
    await _cargarLista(silencioso: true);
    final l = _lista;
    if (l == null || !mounted) return;
    final tramo = l.tramoEn(siguiente.add(const Duration(milliseconds: 500))) ?? l.siguienteDesde(siguiente);
    if (tramo == null || siguiente.isAfter(l.ultima!.subtract(const Duration(seconds: 2)))) {
      _aviso(_t('Llegaste a lo más reciente', "You've reached the latest"));
      return;
    }
    final desde = tramo.contiene(siguiente) ? siguiente : tramo.inicio;
    await _irA(desde);
  }

  Future<void> _saltar(Duration delta) async {
    final ahora = _horaActual;
    if (ahora == null) return;
    final destino = ahora.add(delta);
    final o = _origen;
    // Salto dentro de lo ya descargado: lo hace el reproductor, sin pedir nada.
    if (o != null && !destino.isBefore(o)) {
      final rel = destino.difference(o);
      final cargado = _player.state.buffer;
      if (rel <= cargado && rel <= _player.state.duration) {
        await _player.seek(rel);
        return;
      }
    }
    await _irA(destino, reproducir: _player.state.playing || o != null);
  }

  Future<void> _playPausa() async {
    if (_player.state.playing) {
      await _player.pause();
      return;
    }
    if (_origen == null || _player.state.completed) {
      final c = _cursor;
      if (c != null) await _irA(c);
      return;
    }
    await _player.play();
  }

  Future<void> _ponerVelocidad(double v) async {
    setState(() => _velocidad = v);
    await _player.setRate(v);
  }

  Future<void> _alternarSonido() async {
    setState(() => _silencio = !_silencio);
    await _player.setVolume(_silencio ? 0 : 100);
  }

  Future<void> _capturar() async {
    try {
      final bytes = await _player.screenshot();
      if (bytes == null) {
        _aviso(_t('Todavía no hay imagen', 'No frame yet'));
        return;
      }
      final h = _horaActual ?? DateTime.now();
      await Gal.putImageBytes(bytes, name: 'vigishield_${DateFormat('yyyyMMdd_HHmmss').format(h)}');
      _aviso(_t('Captura guardada en la galería', 'Screenshot saved to gallery'));
    } catch (_) {
      _aviso(_t('No se pudo guardar la captura', 'Could not save the screenshot'));
    }
  }

  // ── Línea de tiempo ────────────────────────────────────────────────────────

  double get _px => _zooms[_zoom];

  void _cambiarDiaSiHaceFalta(DateTime t) {
    final d = DateTime(t.year, t.month, t.day);
    if (_dia != d) _dia = d;
  }

  double _offsetDe(DateTime t) {
    final d = _dia ?? DateTime(t.year, t.month, t.day);
    return t.difference(d).inMilliseconds / 3600000 * _px;
  }

  DateTime _horaDeOffset(double o) {
    final d = _dia!;
    return d.add(Duration(milliseconds: (o / _px * 3600000).round()));
  }

  void _centrarEn(DateTime t) {
    if (!_scroll.hasClients || _arrastrando) return;
    final o = _offsetDe(t).clamp(0.0, _scroll.position.maxScrollExtent);
    if ((o - _scroll.offset).abs() < 0.5) return;
    _seguirAuto = true;
    _scroll.jumpTo(o);
    _seguirAuto = false;
  }

  bool _alDesplazar(ScrollNotification n) {
    if (_seguirAuto || _dia == null) return false;
    if (n is ScrollStartNotification && n.dragDetails != null) {
      _arrastrando = true;
    } else if (n is ScrollUpdateNotification && _arrastrando) {
      setState(() => _cursor = _horaDeOffset(_scroll.offset));
    } else if (n is ScrollEndNotification && _arrastrando) {
      _arrastrando = false;
      final t = _horaDeOffset(_scroll.offset);
      _finFragmento = null;
      _irA(t);
    }
    return false;
  }

  void _cambiarZoom(int delta) {
    final nuevo = (_zoom + delta).clamp(0, _zooms.length - 1);
    if (nuevo == _zoom) return;
    final centro = _cursor;
    setState(() => _zoom = nuevo);
    if (centro != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _centrarEn(centro));
    }
  }

  Future<void> _elegirDia(DateTime d) async {
    final l = _lista;
    if (l == null) return;
    setState(() => _dia = d);
    final tramos = l.delDia(d);
    if (tramos.isEmpty) return;
    // Hoy: lo más reciente. Otro día: desde que empieza lo grabado.
    final hoy = DateTime.now();
    final esHoy = d.year == hoy.year && d.month == hoy.month && d.day == hoy.day;
    final t = esHoy ? tramos.last.fin.subtract(const Duration(minutes: 1)) : tramos.first.inicio;
    await _irA(t.isBefore(tramos.last.inicio) && esHoy ? tramos.last.inicio : t, reproducir: _player.state.playing);
  }

  Future<void> _irAHora() async {
    final base = _cursor ?? DateTime.now();
    final h = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(base),
      helpText: _t('Ir a la hora', 'Go to time'),
    );
    if (h == null || _dia == null) return;
    final d = _dia!;
    _finFragmento = null;
    await _irA(DateTime(d.year, d.month, d.day, h.hour, h.minute));
  }

  // ── Fragmento: ver o guardar ───────────────────────────────────────────────

  Future<void> _fragmento() async {
    final l = _lista;
    final c = _cam;
    if (l == null || c == null || _dia == null) return;
    await _player.pause();
    if (!mounted) return;
    final cursor = _cursor ?? l.ultima!;
    final r = await showModalBottomSheet<_Fragmento>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppColors.surface,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
      builder: (_) => _HojaFragmento(
        lista: l,
        inicial: cursor,
        en: _en,
      ),
    );
    if (r == null || !mounted) return;
    if (r.guardar) {
      await _guardar(c, r.desde, r.hasta);
    } else {
      await _irA(r.desde);
      _finFragmento = r.hasta;
    }
  }

  Future<void> _guardar(CameraConfigModel c, DateTime desde, DateTime hasta) async {
    final cancelar = CancelToken();
    final progreso = ValueNotifier<double?>(null);
    final dir = await getTemporaryDirectory();
    final ruta = '${dir.path}/VigiShield_${DateFormat('yyyyMMdd_HHmmss').format(desde)}.mp4';
    if (!mounted) return;
    var dialogoAbierto = true;
    unawaited(showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        backgroundColor: AppColors.surface,
        title: Text(_t('Guardando video', 'Saving video'),
            style: GoogleFonts.inter(color: AppColors.textPrimary, fontSize: 17)),
        content: ValueListenableBuilder<double?>(
          valueListenable: progreso,
          builder: (_, p, __) => Column(mainAxisSize: MainAxisSize.min, children: [
            LinearProgressIndicator(value: p, color: AppColors.accent),
            const SizedBox(height: 12),
            Text(
              p == null
                  ? _t('Preparando el video en el servidor…', 'Preparing the video on the server…')
                  : '${(p * 100).round()} %',
              style: GoogleFonts.inter(fontSize: 13, color: AppColors.textSecondary),
            ),
          ]),
        ),
        actions: [
          TextButton(
            onPressed: () => cancelar.cancel(),
            child: Text(_t('Cancelar', 'Cancel')),
          ),
        ],
      ),
    ).then((_) => dialogoAbierto = false));

    void cerrar() {
      if (dialogoAbierto && mounted) Navigator.of(context, rootNavigator: true).pop();
    }

    try {
      await _servicio.descargar(c, desde, hasta, ruta, cancelar: cancelar, progreso: (rec, total) {
        progreso.value = total > 0 ? rec / total : null;
      });
      cerrar();
      try {
        if (!await Gal.hasAccess(toAlbum: true)) await Gal.requestAccess(toAlbum: true);
        await Gal.putVideo(ruta, album: 'VigiShield');
        _aviso(_t('Video guardado en la galería (álbum VigiShield)', 'Video saved to the gallery (VigiShield album)'));
      } catch (_) {
        // Sin permiso de galería: que lo comparta o lo guarde en Archivos.
        await Share.shareXFiles([XFile(ruta, mimeType: 'video/mp4')]);
      }
    } on DioException catch (_) {
      cerrar();
      _aviso(_t('Descarga cancelada', 'Download cancelled'));
    } on ApiException catch (e) {
      cerrar();
      _aviso(e.message);
    } catch (_) {
      cerrar();
      _aviso(_t('No se pudo guardar el video', 'Could not save the video'));
    } finally {
      progreso.dispose();
      // Gal copia el archivo a la galería: el temporal sobra (si se compartió,
      // lo borra el sistema al limpiar la caché).
      unawaited(Future<void>.delayed(const Duration(minutes: 5), () async {
        try {
          await File(ruta).delete();
        } catch (_) {}
      }));
    }
  }

  // ── Pantalla completa ──────────────────────────────────────────────────────

  Future<void> _pantallaCompleta() async {
    OrientacionApp.instance.setVideoCompleto(true);
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    if (!mounted) return;
    await Navigator.of(context, rootNavigator: true).push(MaterialPageRoute<void>(
      fullscreenDialog: true,
      builder: (_) => Scaffold(
        backgroundColor: Colors.black,
        body: Stack(children: [
          Center(child: Video(controller: _video, controls: NoVideoControls)),
          Positioned.fill(child: _controles(completa: true)),
        ]),
      ),
    ));
    OrientacionApp.instance.setVideoCompleto(false);
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  }

  // ── UI ─────────────────────────────────────────────────────────────────────

  void _aviso(String texto) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(texto), behavior: SnackBarBehavior.floating));
  }

  String _diaCorto(DateTime d) {
    final hoy = DateTime.now();
    final h = DateTime(hoy.year, hoy.month, hoy.day);
    if (d == h) return _t('Hoy', 'Today');
    if (d == h.subtract(const Duration(days: 1))) return _t('Ayer', 'Yesterday');
    const es = ['lun', 'mar', 'mié', 'jue', 'vie', 'sáb', 'dom'];
    const en = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
    return '${(_en ? en : es)[d.weekday - 1]} ${d.day}/${d.month.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final cams = _camaras(context.watch<CameraProvider>());
    return Scaffold(
      backgroundColor: AppColors.background,
      body: SafeArea(
        bottom: false,
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 12, 8),
            child: Row(children: [
              Expanded(
                child: Text(_t('Grabaciones', 'Recordings'),
                    style: GoogleFonts.inter(
                        fontSize: 26, fontWeight: FontWeight.w700, color: AppColors.textPrimary, letterSpacing: -0.5)),
              ),
              IconButton(
                tooltip: _t('Actualizar', 'Refresh'),
                icon: Icon(Icons.refresh, color: AppColors.textSecondary),
                onPressed: _cam == null ? null : () => _cargarLista(),
              ),
            ]),
          ),
          if (cams.length > 1)
            SizedBox(
              height: 40,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                children: [
                  for (final c in cams)
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: ChoiceChip(
                        avatar: const Icon(Icons.videocam_outlined, size: 16),
                        label: Text(c.name),
                        selected: c.id == _cam?.id,
                        onSelected: (_) => _elegirCamara(c),
                      ),
                    ),
                ],
              ),
            ),
          Expanded(child: _contenido(cams)),
        ]),
      ),
    );
  }

  Widget _contenido(List<CameraConfigModel> cams) {
    if (cams.isEmpty) {
      return _vacio(Icons.videocam_off_outlined, _t('No hay cámaras con grabación', 'No cameras with recording'),
          _t('Se graba cada cámara que transmite por el servidor de Oracle.',
              'Every camera streaming through the Oracle server is recorded.'));
    }
    if (_cargandoLista && _lista == null) return Center(child: VsCargando(color: AppColors.accent));
    if (_error != null && _lista == null) {
      return _vacio(Icons.cloud_off_rounded, _error!, '', reintentar: () => _cargarLista());
    }
    final l = _lista;
    if (l == null || l.tramos.isEmpty) {
      return _vacio(Icons.history_toggle_off, _t('Todavía no hay grabaciones', 'No recordings yet'),
          _t('Se graba mientras la cámara transmite y se guardan los últimos 14 días.',
              'Recording happens while the camera streams; the last 14 days are kept.'),
          reintentar: () => _cargarLista());
    }
    final ahora = _horaActual;
    return ListView(
      padding: const EdgeInsets.only(bottom: 24),
      children: [
        // Video
        AspectRatio(
          aspectRatio: 16 / 9,
          child: Container(
            color: Colors.black,
            child: Stack(children: [
              Positioned.fill(child: Video(controller: _video, controls: NoVideoControls)),
              if (_origen == null)
                Positioned.fill(
                  child: Center(
                    child: Text(_t('Toca ▶ para ver', 'Tap ▶ to play'),
                        style: GoogleFonts.inter(color: Colors.white70, fontSize: 13)),
                  ),
                ),
              Positioned.fill(child: _controles(completa: false)),
            ]),
          ),
        ),
        // Hora grande
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 14, 20, 4),
          child: Row(children: [
            Text(
              ahora == null ? '--:--:--' : DateFormat('HH:mm:ss').format(ahora),
              style: GoogleFonts.robotoMono(fontSize: 28, fontWeight: FontWeight.w600, color: AppColors.textPrimary),
            ),
            const SizedBox(width: 10),
            if (ahora != null)
              Text(_diaCorto(DateTime(ahora.year, ahora.month, ahora.day)),
                  style: GoogleFonts.inter(fontSize: 14, color: AppColors.textSecondary)),
            const Spacer(),
            if (_finFragmento != null)
              Chip(
                label: Text('${_t('hasta', 'until')} ${DateFormat('HH:mm:ss').format(_finFragmento!)}'),
                onDeleted: () => setState(() => _finFragmento = null),
              ),
          ]),
        ),
        // Días
        SizedBox(
          height: 40,
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            children: [
              for (final d in l.dias)
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: ChoiceChip(
                    label: Text(_diaCorto(d)),
                    selected: d == _dia,
                    onSelected: (_) => _elegirDia(d),
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        _lineaDeTiempo(l),
        // Zoom de la línea de tiempo
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Row(children: [
            IconButton(
              tooltip: _t('Alejar', 'Zoom out'),
              icon: const Icon(Icons.zoom_out),
              onPressed: _zoom > 0 ? () => _cambiarZoom(-1) : null,
            ),
            Expanded(
              child: Text(
                _t('Arrastra la línea para buscar · las franjas son lo grabado',
                    'Drag the timeline to search · bars are what was recorded'),
                textAlign: TextAlign.center,
                style: GoogleFonts.inter(fontSize: 11, color: AppColors.textMuted),
              ),
            ),
            IconButton(
              tooltip: _t('Acercar', 'Zoom in'),
              icon: const Icon(Icons.zoom_in),
              onPressed: _zoom < _zooms.length - 1 ? () => _cambiarZoom(1) : null,
            ),
          ]),
        ),
        const SizedBox(height: 6),
        // Acciones
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Wrap(spacing: 10, runSpacing: 10, children: [
            _Accion(icon: Icons.schedule, texto: _t('Ir a una hora', 'Go to time'), onTap: _irAHora),
            _Accion(icon: Icons.content_cut, texto: _t('Fragmento (ver o guardar)', 'Clip (view or save)'), onTap: _fragmento),
            _Accion(icon: Icons.camera_alt_outlined, texto: _t('Captura', 'Screenshot'), onTap: _capturar),
          ]),
        ),
        const SizedBox(height: 14),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: Text(
            _t('Disponible desde el ${DateFormat('dd/MM HH:mm').format(l.primera!)}. Se guardan los últimos 14 días; '
                    'si la cámara se desconecta, ese rato no queda grabado.',
                'Available since ${DateFormat('dd/MM HH:mm').format(l.primera!)}. The last 14 days are kept; '
                    'while the camera is disconnected nothing is recorded.'),
            style: GoogleFonts.inter(fontSize: 11, color: AppColors.textMuted, height: 1.4),
          ),
        ),
      ],
    );
  }

  Widget _vacio(IconData icono, String titulo, String texto, {VoidCallback? reintentar}) => Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Icon(icono, size: 52, color: AppColors.textMuted),
            const SizedBox(height: 14),
            Text(titulo,
                textAlign: TextAlign.center,
                style: GoogleFonts.inter(fontSize: 17, fontWeight: FontWeight.w600, color: AppColors.textPrimary)),
            if (texto.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(texto,
                  textAlign: TextAlign.center,
                  style: GoogleFonts.inter(fontSize: 13, color: AppColors.textSecondary, height: 1.4)),
            ],
            if (reintentar != null) ...[
              const SizedBox(height: 12),
              TextButton.icon(onPressed: reintentar, icon: const Icon(Icons.refresh), label: Text(_t('Reintentar', 'Retry'))),
            ],
          ]),
        ),
      );

  Widget _lineaDeTiempo(ListaGrabaciones l) {
    final dia = _dia;
    if (dia == null) return const SizedBox(height: 72);
    return LayoutBuilder(builder: (context, cons) {
      final ancho = cons.maxWidth;
      return SizedBox(
        height: 72,
        child: Stack(children: [
          NotificationListener<ScrollNotification>(
            onNotification: _alDesplazar,
            child: SingleChildScrollView(
              controller: _scroll,
              scrollDirection: Axis.horizontal,
              physics: const ClampingScrollPhysics(),
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: ancho / 2),
                child: CustomPaint(
                  size: Size(24 * _px, 72),
                  painter: _PintorLinea(
                    tramos: l.delDia(dia),
                    dia: dia,
                    pxPorHora: _px,
                    fondo: AppColors.surface,
                    grabado: AppColors.accent.withValues(alpha: 0.55),
                    texto: AppColors.textSecondary,
                    linea: AppColors.border,
                  ),
                ),
              ),
            ),
          ),
          // Aguja central
          Positioned(
            left: ancho / 2 - 1,
            top: 0,
            bottom: 0,
            child: IgnorePointer(child: Container(width: 2, color: AppColors.alertRed)),
          ),
          if (_arrastrando && _cursor != null)
            Positioned(
              left: ancho / 2 - 40,
              top: 0,
              child: IgnorePointer(
                child: Container(
                  width: 80,
                  padding: const EdgeInsets.symmetric(vertical: 2),
                  decoration: BoxDecoration(color: AppColors.alertRed, borderRadius: BorderRadius.circular(6)),
                  child: Text(DateFormat('HH:mm:ss').format(_cursor!),
                      textAlign: TextAlign.center,
                      style: GoogleFonts.robotoMono(fontSize: 12, color: Colors.white)),
                ),
              ),
            ),
        ]),
      );
    });
  }

  /// Controles sobre el video (también en pantalla completa). Se redibujan con
  /// los streams del reproductor, no con setState de esta pantalla.
  Widget _controles({required bool completa}) {
    return StreamBuilder<Duration>(
      stream: _player.stream.position,
      builder: (context, _) {
        final playing = _player.state.playing;
        final cargando = _abriendo || (_player.state.buffering && _origen != null);
        final hora = _horaActual;
        Widget boton(IconData i, String tip, VoidCallback f, {double size = 26}) => IconButton(
              tooltip: tip,
              iconSize: size,
              color: Colors.white,
              onPressed: f,
              icon: Icon(i),
            );
        return Container(
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Colors.transparent, Colors.transparent, Colors.black54],
            ),
          ),
          child: Stack(children: [
            if (completa && hora != null)
              Positioned(
                top: 16,
                left: 20,
                child: Text(DateFormat('dd/MM HH:mm:ss').format(hora),
                    style: GoogleFonts.robotoMono(color: Colors.white, fontSize: 16)),
              ),
            if (cargando)
              const Center(child: SizedBox(width: 36, height: 36, child: CircularProgressIndicator(strokeWidth: 3, color: Colors.white))),
            Positioned(
              left: 0,
              right: 0,
              bottom: completa ? 12 : 0,
              child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                PopupMenuButton<double>(
                  tooltip: _t('Velocidad', 'Speed'),
                  initialValue: _velocidad,
                  onSelected: _ponerVelocidad,
                  itemBuilder: (_) => [
                    for (final v in _velocidades)
                      PopupMenuItem(value: v, child: Text('${v == v.roundToDouble() ? v.toInt() : v}×')),
                  ],
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    child: Text('${_velocidad == _velocidad.roundToDouble() ? _velocidad.toInt() : _velocidad}×',
                        style: GoogleFonts.inter(color: Colors.white, fontWeight: FontWeight.w700, fontSize: 14)),
                  ),
                ),
                boton(Icons.replay, _t('Atrás 1 min', 'Back 1 min'), () => _saltar(const Duration(minutes: -1)), size: 22),
                boton(Icons.replay_10, _t('Atrás 10 s', 'Back 10 s'), () => _saltar(const Duration(seconds: -10))),
                boton(playing ? Icons.pause_circle_filled : Icons.play_circle_fill,
                    playing ? _t('Pausa', 'Pause') : _t('Reproducir', 'Play'), _playPausa,
                    size: 44),
                boton(Icons.forward_10, _t('Adelante 10 s', 'Forward 10 s'), () => _saltar(const Duration(seconds: 10))),
                Transform.flip(
                  flipX: true,
                  child: boton(Icons.replay, _t('Adelante 1 min', 'Forward 1 min'),
                      () => _saltar(const Duration(minutes: 1)), size: 22),
                ),
                boton(_silencio ? Icons.volume_off : Icons.volume_up, _t('Sonido', 'Sound'), _alternarSonido, size: 22),
                boton(completa ? Icons.fullscreen_exit : Icons.fullscreen,
                    completa ? _t('Salir', 'Exit') : _t('Pantalla completa', 'Fullscreen'),
                    () => completa ? Navigator.of(context).pop() : _pantallaCompleta(),
                    size: 24),
              ]),
            ),
          ]),
        );
      },
    );
  }
}

class _Accion extends StatelessWidget {
  final IconData icon;
  final String texto;
  final VoidCallback onTap;
  const _Accion({required this.icon, required this.texto, required this.onTap});

  @override
  Widget build(BuildContext context) => ActionChip(
        avatar: Icon(icon, size: 18, color: AppColors.accent),
        label: Text(texto),
        onPressed: onTap,
      );
}

class _PintorLinea extends CustomPainter {
  final List<TramoGrabacion> tramos;
  final DateTime dia;
  final double pxPorHora;
  final Color fondo, grabado, texto, linea;
  _PintorLinea({
    required this.tramos,
    required this.dia,
    required this.pxPorHora,
    required this.fondo,
    required this.grabado,
    required this.texto,
    required this.linea,
  });

  double _x(DateTime t) => t.difference(dia).inMilliseconds / 3600000 * pxPorHora;

  @override
  void paint(Canvas canvas, Size size) {
    const barraY = 30.0, barraH = 26.0;
    canvas.drawRRect(
        RRect.fromRectAndRadius(Rect.fromLTWH(0, barraY, size.width, barraH), const Radius.circular(4)),
        Paint()..color = fondo);
    final p = Paint()..color = grabado;
    for (final t in tramos) {
      final a = _x(t.inicio), b = math.max(_x(t.fin), a + 1.5);
      canvas.drawRect(Rect.fromLTRB(a, barraY, b, barraY + barraH), p);
    }
    // Marcas: cada hora con etiqueta; con más zoom, cada 10 min / 1 min.
    final paso = pxPorHora >= 1500 ? 1 : (pxPorHora >= 400 ? 10 : (pxPorHora >= 100 ? 30 : 60)); // minutos
    final etiquetaCada = pxPorHora >= 1500 ? 5 : (pxPorHora >= 400 ? 30 : (pxPorHora >= 100 ? 60 : 180));
    final pl = Paint()
      ..color = linea
      ..strokeWidth = 1;
    for (var m = 0; m <= 24 * 60; m += paso) {
      final x = m / 60 * pxPorHora;
      final larga = m % etiquetaCada == 0;
      canvas.drawLine(Offset(x, barraY - (larga ? 8 : 4)), Offset(x, barraY), pl);
      if (larga) {
        final tp = TextPainter(
          text: TextSpan(
            text: '${(m ~/ 60).toString().padLeft(2, '0')}:${(m % 60).toString().padLeft(2, '0')}',
            style: TextStyle(color: texto, fontSize: 10),
          ),
          textDirection: TextDirection.ltr,
        )..layout();
        tp.paint(canvas, Offset(x - tp.width / 2, 4));
      }
    }
  }

  @override
  bool shouldRepaint(covariant _PintorLinea old) =>
      old.tramos.length != tramos.length ||
      (tramos.isNotEmpty && old.tramos.last != tramos.last) ||
      old.dia != dia ||
      old.pxPorHora != pxPorHora ||
      old.grabado != grabado;
}

/// Resultado de la hoja «Fragmento».
class _Fragmento {
  final DateTime desde, hasta;
  final bool guardar;
  const _Fragmento(this.desde, this.hasta, {required this.guardar});
}

class _HojaFragmento extends StatefulWidget {
  final ListaGrabaciones lista;
  final DateTime inicial;
  final bool en;
  const _HojaFragmento({required this.lista, required this.inicial, required this.en});

  @override
  State<_HojaFragmento> createState() => _HojaFragmentoState();
}

class _HojaFragmentoState extends State<_HojaFragmento> {
  late DateTime _desde;
  late DateTime _hasta;

  String _t(String es, String en) => widget.en ? en : es;

  @override
  void initState() {
    super.initState();
    _desde = widget.inicial.subtract(const Duration(minutes: 1));
    _hasta = widget.inicial.add(const Duration(minutes: 1));
    final ult = widget.lista.ultima!;
    if (_hasta.isAfter(ult)) _hasta = ult;
    if (!_desde.isBefore(_hasta)) _desde = _hasta.subtract(const Duration(minutes: 2));
  }

  Future<void> _elegir(bool desde) async {
    final base = desde ? _desde : _hasta;
    final dia = await showDatePicker(
      context: context,
      initialDate: base,
      firstDate: DateTime(widget.lista.primera!.year, widget.lista.primera!.month, widget.lista.primera!.day),
      lastDate: DateTime.now(),
      helpText: desde ? _t('Día de inicio', 'Start day') : _t('Día de fin', 'End day'),
    );
    if (dia == null || !mounted) return;
    final h = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(base),
      helpText: desde ? _t('Desde', 'From') : _t('Hasta', 'To'),
    );
    if (h == null) return;
    final t = DateTime(dia.year, dia.month, dia.day, h.hour, h.minute);
    setState(() {
      if (desde) {
        _desde = t;
        if (!_hasta.isAfter(_desde)) _hasta = _desde.add(const Duration(minutes: 5));
      } else {
        _hasta = t;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final dur = _hasta.difference(_desde);
    final grabado = widget.lista.grabadoEntre(_desde, _hasta);
    final valido = dur > Duration.zero && grabado > Duration.zero;
    final muyLargo = dur > GrabacionesService.maxDescarga;
    // ~0,6 Mbps de la cámara principal → ~4,5 MB por minuto (aproximado).
    final mb = (grabado.inSeconds / 60 * 4.5).round();
    final f = DateFormat('dd/MM HH:mm');
    String dura(Duration d) => d.inHours > 0 ? '${d.inHours} h ${d.inMinutes % 60} min' : '${d.inMinutes} min ${d.inSeconds % 60} s';

    return Padding(
      padding: EdgeInsets.fromLTRB(20, 16, 20, 20 + MediaQuery.of(context).viewInsets.bottom),
      child: SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Center(
            child: Container(
                width: 40, height: 4, decoration: BoxDecoration(color: AppColors.border, borderRadius: BorderRadius.circular(2))),
          ),
          const SizedBox(height: 14),
          Text(_t('Fragmento', 'Clip'),
              style: GoogleFonts.inter(fontSize: 18, fontWeight: FontWeight.w700, color: AppColors.textPrimary)),
          const SizedBox(height: 4),
          Text(_t('Elige de qué hora a qué hora. Puedes verlo o guardarlo en el teléfono (máximo 2 horas).',
                  'Pick the start and end time. You can watch it or save it to your phone (2 hours max).'),
              style: GoogleFonts.inter(fontSize: 12, color: AppColors.textSecondary, height: 1.4)),
          const SizedBox(height: 16),
          Row(children: [
            Expanded(child: _Campo(titulo: _t('Desde', 'From'), valor: f.format(_desde), onTap: () => _elegir(true))),
            const SizedBox(width: 10),
            Expanded(child: _Campo(titulo: _t('Hasta', 'To'), valor: f.format(_hasta), onTap: () => _elegir(false))),
          ]),
          const SizedBox(height: 10),
          Wrap(spacing: 8, children: [
            for (final m in [1, 5, 15, 30, 60])
              ActionChip(
                label: Text(m < 60 ? '$m min' : '1 h'),
                onPressed: () => setState(() => _hasta = _desde.add(Duration(minutes: m))),
              ),
          ]),
          const SizedBox(height: 12),
          Text(
            !valido
                ? _t('No hay nada grabado en ese rango.', 'Nothing was recorded in that range.')
                : muyLargo
                    ? _t('Para guardar, elige 2 horas o menos (puedes verlo igual).',
                        'To save, pick 2 hours or less (you can still watch it).')
                    : _t('Grabado: ${dura(grabado)} · ≈ $mb MB al guardarlo', 'Recorded: ${dura(grabado)} · ≈ $mb MB to save'),
            style: GoogleFonts.inter(
                fontSize: 12, color: !valido || muyLargo ? AppColors.warningAmber : AppColors.textSecondary),
          ),
          const SizedBox(height: 16),
          Row(children: [
            Expanded(
              child: OutlinedButton.icon(
                onPressed: valido ? () => Navigator.pop(context, _Fragmento(_desde, _hasta, guardar: false)) : null,
                icon: const Icon(Icons.play_arrow),
                label: Text(_t('Ver', 'Watch')),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: FilledButton.icon(
                onPressed: valido && !muyLargo
                    ? () => Navigator.pop(context, _Fragmento(_desde, _hasta, guardar: true))
                    : null,
                icon: const Icon(Icons.download),
                label: Text(_t('Guardar', 'Save')),
              ),
            ),
          ]),
        ]),
      ),
    );
  }
}

class _Campo extends StatelessWidget {
  final String titulo, valor;
  final VoidCallback onTap;
  const _Campo({required this.titulo, required this.valor, required this.onTap});

  @override
  Widget build(BuildContext context) => InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: AppColors.background,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: AppColors.border),
          ),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(titulo, style: GoogleFonts.inter(fontSize: 11, color: AppColors.textSecondary)),
            const SizedBox(height: 2),
            Text(valor,
                style: GoogleFonts.robotoMono(fontSize: 15, fontWeight: FontWeight.w600, color: AppColors.textPrimary)),
          ]),
        ),
      );
}
