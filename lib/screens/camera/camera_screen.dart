import '../../core/modo_app.dart';
import '../../core/utils/pantalla_encendida.dart';
import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:gal/gal.dart';
import 'package:go_router/go_router.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:intl/intl.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:provider/provider.dart';

import '../../core/i18n/app_localizations.dart';
import '../../core/network/api_client.dart';
import '../../core/storage/auth_storage.dart';
import '../../core/theme/app_theme.dart';
import '../../data/models/camera_config_model.dart';
import '../../data/models/security_event_model.dart';
import '../../providers/auth_provider.dart';
import '../../providers/camera_provider.dart';
import '../../providers/event_provider.dart';
import '../../providers/ui_provider.dart';
import '../../widgets/servidor_video_caido.dart';
import '../../data/services/mobile_camera_publisher.dart';
import '../../data/services/estado_transmision.dart';
import 'aviso_sin_transmision.dart';
import 'guardia_cupo.dart';
import '../../widgets/vs_cargando.dart';

enum _ViewMode { single, grid, ai }

const cameraVideoConfiguration = VideoControllerConfiguration(
  androidAttachSurfaceAfterVideoParameters: false,
);

String buildAiFrameUrl(String aiBaseUrl, String cameraId) =>
    '$aiBaseUrl/frame/${Uri.encodeComponent(cameraId)}';

class CameraScreen extends StatefulWidget {
  const CameraScreen({super.key});

  @override
  State<CameraScreen> createState() => _CameraScreenState();
}

class _CameraScreenState extends State<CameraScreen>
    with WidgetsBindingObserver {
  // ── libmpv player (single view) ──────────────────────────────────────────────
  Player? _player;
  VideoController? _videoController;
  StreamSubscription<bool>? _playingSub;
  StreamSubscription<String>? _errorSub;
  StreamSubscription<int?>? _widthSub;
  StreamSubscription<PlayerLog>? _logSub;
  bool _isPlaying = false;
  // True once libmpv has actually decoded a video frame (width > 0). mpv reports
  // `playing=true` as soon as it connects — BEFORE the first keyframe is decoded
  // — so on this camera (long keyframe interval) we'd hide the spinner and show a
  // black frame with no recovery. We gate the overlay + watchdog on real video.
  bool _hasVideo = false;
  String? _error;

  // Non-destructive recovery. libmpv's `error` stream fires for benign demux
  // warnings too, so we DON'T re-open on every error (that interrupts a healthy
  // stream and causes the "blink"). Instead a stall watchdog only re-opens when
  // playback is genuinely stopped for several seconds. A separate "stable" timer
  // clears the failure budget after sustained playback, so a brief 1-2 s play
  // can't reset the count and make us thrash.
  Timer? _reopenTimer; // pending re-open after a stall/failure
  Timer? _stallTimer; // fires recovery if not playing for a grace window
  Timer? _stableTimer; // clears failure budget after sustained playback
  int _rtspFailures = 0; // consecutive RTSP failures (→ HLS fallback at 3)
  int _hlsFailures = 0; // consecutive HLS failures (→ hard error eventually)
  bool _opening = false; // guards against overlapping open() calls

  // Prefer RTSP (≈1-2 s latency, real time). Falls back to HLS after repeated
  // failures. Both paths are now authenticated: RTSP reads carry a short signed
  // stream token as the RTSP password (MediaMTX validates it); HLS carries the
  // viewer JWT as a Bearer header through the nginx proxy.
  bool _useRtsp = true;
  // Cámara cuyo video está abierto. Si la lista cambia y la seleccionada deja
  // de ser esta (por ejemplo, porque se borró), se cierra o se cambia.
  String? _camaraAbierta;
  // El video de ejemplo conserva su cámara al pedir «Otro video»: lo que
  // cambia es el stream. Sin comparar la clave seguía el video anterior.
  String? _claveAbierta;
  bool _reabrirAlVolver = false;
  CameraProvider? _camaras;
  // Este teléfono reinicia su transmisión al girarlo: el video abierto queda
  // de la sesión anterior (otro tamaño u orientación) y hay que reabrirlo.
  MobileCameraPublisher? _publicador;
  bool _publicadorActivo = false;
  bool _reabrirStream = false;
  // La cámara es un celular y nadie la transmite (salieron de la app y la
  // transmisión se cortó). En vez de «Conectando…» para siempre se explica y
  // se ofrece transmitir desde aquí. Mientras tanto se vuelve a consultar cada
  // pocos segundos, por si empieza a transmitir otro celular.
  bool _sinTransmision = false;
  String? _errorTransmitir;
  Timer? _transmisionTimer;
  // Última hora (local) en que cambió el estado que publica la IA. Si deja de
  // cambiar, la IA no está procesando (p. ej. reconectando con la cámara) y el
  // cuadro que se ve es viejo: se avisa en vez de mostrarlo como si fuera en vivo.
  Object? _aiUltimoTs;
  DateTime? _aiTsCambio;
  int _openGeneration = 0;
  Future<void>? _tokenFetch; // una sola peticion de token aunque abran varios

  // Authorization header (viewer JWT) sent with every camera request — HLS
  // playback (libmpv httpHeaders) and the AI frame/status polls.
  Map<String, String> _authHeaders = {};

  // Short signed token used as the RTSP password (a full JWT is too long for
  // ffmpeg's RTSP credential buffer). Fetched from the JWT-gated /ai/stream-token
  // and cached until shortly before it expires.
  String? _streamToken;
  int _streamTokenExp = 0; // unix seconds

  // Debug: which protocol is actually playing right now ('RTSP' / 'HLS' / '—').
  String _activeProtocol = '—';
  bool _rtspFellBack = false;

  // ── View modes ──────────────────────────────────────────────────────────────
  _ViewMode _viewMode = _ViewMode.single;

  // ── Multi-cam grid ──────────────────────────────────────────────────────────
  final Map<String, Player> _gridPlayers = {};
  final Map<String, VideoController> _gridControllers = {};

  // ── Screenshot ──────────────────────────────────────────────────────────────
  bool _savingScreenshot = false;

  // ── Fullscreen (immersive) ───────────────────────────────────────────────────
  // Hides the overlay bars + the system status/nav bars for an unobstructed view.
  bool _immersive = false;

  // ── AI view (polls annotated frames from Python backend on :5050) ───────────
  Timer? _aiFrameTimer;
  Uint8List? _aiFrame;
  int _aiPollGeneration = 0;
  final _aiDio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 3),
      receiveTimeout: const Duration(seconds: 3),
      responseType: ResponseType.bytes,
    ),
  );

  // Live detection status (current activity, suspicious flag, objects, faces),
  // polled from /status/{camId} so the AI view can show a banner.
  Timer? _aiStatusTimer;
  Map<String, dynamic>? _aiStatus;
  final _statusDio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 3),
      receiveTimeout: const Duration(seconds: 3),
      responseType: ResponseType.json,
    ),
  );

  // ── Real-event live alert ────────────────────────────────────────────────────
  Timer? _eventPollTimer;
  DateTime _lastSeenEventTime = DateTime.now().toUtc();
  bool _showLiveAlert = false;
  SecurityEventModel? _liveAlertEvent;
  // Client-side de-dup: don't re-show a banner for the same event type within
  // this window, on top of the backend's per-type cooldown.
  final Map<String, DateTime> _alertCooldownByType = {};
  static const _clientAlertCooldown = Duration(seconds: 45);

  // ── Orientation guard ────────────────────────────────────────────────────────
  bool _isActive = true;

  // Shared 1 Hz clock for the on-screen time.
  final Stream<void> _clock = Stream<void>.periodic(const Duration(seconds: 1))
      .asBroadcastStream(
        onListen: (subscription) => subscription.resume(),
        onCancel: (subscription) => subscription.pause(),
      );

  // ──────────────────────────────────────────────────────────────────────────────
  // Lifecycle
  // ──────────────────────────────────────────────────────────────────────────────

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    PantallaEncendida.pedir('camara');
    _camaras = context.read<CameraProvider>()..addListener(_alCambiarCamaras);
    _publicador = context.read<MobileCameraPublisher?>();
    _publicadorActivo = _publicador?.isPublishing ?? false;
    _publicador?.addListener(_alCambiarPublicador);
    // Orientation is owned by MainShell (camera tab = landscape). This screen
    // must NOT set orientation itself — it lives in an IndexedStack and stays
    // alive on other tabs, so forcing landscape here rotates the other tabs.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _initStream();
      _startEventPolling();
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Las ramas del IndexedStack siguen montadas: activate/deactivate no
    // indican su visibilidad. go_router desactiva su TickerMode al ocultarlas.
    final active = TickerMode.of(context);
    if (active == _isActive) return;
    _isActive = active;
    if (active) {
      _startEventPolling();
      if (_reabrirAlVolver) {
        _reabrirAlVolver = false;
        _alCambiarCamaras();
      } else if (_reabrirStream) {
        _reabrirStream = false;
        if (_viewMode == _ViewMode.single) {
          _resetStreamRecovery(forceRtsp: true);
          _openStream();
        }
      }
    } else {
      _eventPollTimer?.cancel();
    }
  }

  @override
  void deactivate() {
    _isActive = false;
    _cancelRecoveryTimers();
    _dejarDeVigilarTransmision();
    _stopAiFramePoller();
    // El aviso emergente de evento solo tiene sentido mientras se mira la cámara.
    // Dejarlo corriendo hacía que, estando en el historial, el refresco de fondo
    // recortara la lista a la primera página cada 15 s.
    _eventPollTimer?.cancel();
    _player?.pause();
    for (final p in _gridPlayers.values) {
      p.pause();
    }
    // Always restore the system bars + bottom nav when leaving the camera tab.
    if (_immersive) {
      _immersive = false;
      context.read<UiProvider>().setCameraFullscreen(false);
    }
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.deactivate();
  }

  /// La lista de cámaras cambió. Si la que se está viendo ya no es la
  /// seleccionada (se borró o se cambió), se deja de reproducir: antes el
  /// video de una cámara eliminada seguía corriendo en la pestaña.
  void _alCambiarCamaras() {
    if (!mounted) return;
    final provider = _camaras!;
    final vigentes = provider.cameras.map((c) => c.id).toSet();
    for (final id in _gridPlayers.keys.where((k) => !vigentes.contains(k)).toList()) {
      unawaited(_gridPlayers.remove(id)!.dispose());
      _gridControllers.remove(id);
    }
    final sel = provider.selectedCamera;
    if (sel?.id == _camaraAbierta && sel?.streamKey == _claveAbierta) return;
    _log('camera list changed: $_camaraAbierta -> ${sel?.id}');
    _cancelRecoveryTimers();
    _stopAiFramePoller();
    unawaited(_player?.stop());
    setState(() {
      _camaraAbierta = null;
      _claveAbierta = null;
      _aiFrame = null;
      _aiStatus = null;
      _hasVideo = false;
      _isPlaying = false;
      _error = null;
      _sinTransmision = false;
      _errorTransmitir = null;
    });
    if (sel == null) return; // sin cámaras: se muestra el estado vacío
    if (!_isActive) {
      _reabrirAlVolver = true; // pestaña oculta: se abre al volver
      return;
    }
    // Recién pedido el video de ejemplo: se abre en modo IA para ver qué
    // detecta el motor (el video en vivo solo mostraría la escena).
    if (sel.isSample && provider.abrirEnModoIa) {
      provider.abrirEnModoIa = false;
      if (_viewMode != _ViewMode.ai) setState(() => _viewMode = _ViewMode.ai);
    }
    if (sel.sinIa && _viewMode == _ViewMode.ai) setState(() => _viewMode = _ViewMode.single); // retransmisión sin IA
    if (_viewMode == _ViewMode.ai) {
      _camaraAbierta = sel.id;
      _claveAbierta = sel.streamKey;
      _startAiFramePoller();
    } else if (_viewMode == _ViewMode.single) {
      _resetStreamRecovery(forceRtsp: true);
      _openStream();
    }
  }

  /// Este teléfono empezó (o reanudó tras un giro) su transmisión. Si es la
  /// cámara que se está viendo, el reproductor sigue con la sesión anterior:
  /// el video quedaba vertical con la app en horizontal, o en «Conectando…».
  void _alCambiarPublicador() {
    final pub = _publicador;
    if (pub == null || !mounted) return;
    final empezo = pub.isPublishing && !_publicadorActivo;
    _publicadorActivo = pub.isPublishing;
    if (!empezo || _camaras?.selectedCamera?.id != pub.cameraId) return;
    _log('own publisher (re)started → reopening stream');
    _quitarAvisoTransmision();
    if (!_isActive) {
      _reabrirStream = true;
      return;
    }
    if (_viewMode != _ViewMode.single) return;
    _resetStreamRecovery(forceRtsp: true);
    // El servidor tarda un momento en tener lista la sesión nueva.
    _reopenTimer = Timer(const Duration(milliseconds: 1500), () {
      if (mounted && _isActive && _viewMode == _ViewMode.single) _openStream();
    });
  }

  /// ¿Nadie transmite la cámara seleccionada (la de un celular)? En ese caso
  /// se muestra el aviso, se deja de intentar abrir el video y devuelve true.
  /// Si no se pudo saber (sin red), se sigue como antes.
  Future<bool> _comprobarTransmision() async {
    final cam = context.read<CameraProvider>().selectedCamera;
    if (cam == null ||
        !cam.isMobileWebRtc ||
        transmiteEsteTelefono(cam, context.read<MobileCameraPublisher?>())) {
      _quitarAvisoTransmision();
      return false;
    }
    final enVivo = await context.read<EstadoTransmision?>()?.enVivo(cam);
    if (!mounted) return false;
    // Mientras se consultaba pudo cambiar la cámara o empezar a transmitir.
    if (context.read<CameraProvider>().selectedCamera?.id != cam.id ||
        !faltaTransmitir(cam, context.read<MobileCameraPublisher?>(), enVivo)) {
      _quitarAvisoTransmision();
      return false;
    }
    if (!_sinTransmision) {
      _log('phone camera not streaming → showing notice');
      _cancelRecoveryTimers();
      unawaited(_player?.stop());
      setState(() {
        _sinTransmision = true;
        _hasVideo = false;
        _error = null;
      });
    }
    _vigilarTransmision();
    return true;
  }

  void _quitarAvisoTransmision() {
    if (!_sinTransmision || !mounted) return;
    setState(() {
      _sinTransmision = false;
      _errorTransmitir = null;
    });
  }

  /// Vuelve a consultar cada 5 s mientras haga falta.
  void _vigilarTransmision() {
    _transmisionTimer ??= Timer.periodic(
      const Duration(seconds: 5),
      (_) => _alVigilarTransmision(),
    );
  }

  void _dejarDeVigilarTransmision() {
    _transmisionTimer?.cancel();
    _transmisionTimer = null;
  }

  Future<void> _alVigilarTransmision() async {
    if (!mounted || !_isActive) return;
    final cam = camSeleccionada;
    if (cam == null || !cam.isMobileWebRtc || _viewMode == _ViewMode.grid) {
      _dejarDeVigilarTransmision();
      _quitarAvisoTransmision();
      return;
    }
    // Vista IA: no tiene vigilante de reproducción, así que se consulta
    // siempre. Si el otro celular deja de transmitir mientras se mira,
    // aparece el aviso en vez de un cuadro congelado.
    if (_viewMode == _ViewMode.ai) {
      await _comprobarTransmision();
      return;
    }
    // Video en vivo: el vigilante de reproducción ya detecta un corte, así
    // que esto solo hace falta mientras se ve el aviso. Abrir el video vuelve
    // a consultar y, si ya transmite, quita el aviso.
    if (!_sinTransmision) {
      _dejarDeVigilarTransmision();
      return;
    }
    _resetStreamRecovery(forceRtsp: true);
    await _openStream();
  }

  /// Botón del aviso: transmite la cámara seleccionada desde este celular.
  /// Si sale bien, [_alCambiarPublicador] quita el aviso y abre el video.
  Future<void> _transmitirAqui() async {
    final cam = camSeleccionada;
    if (cam == null) return;
    setState(() => _errorTransmitir = null);
    final error = await transmitirDesdeEsteCelular(context, cam);
    if (mounted && error != null) setState(() => _errorTransmitir = error);
  }

  // Grep logcat with:  adb logcat | grep -E "VS-CAM|VS-MPV"
  void _log(String msg) {
    final t = DateTime.now().toIso8601String().substring(11, 23);
    final tag = msg.startsWith('mpv') ? 'VS-MPV' : 'VS-CAM';
    debugPrint('[$tag $t] $msg');
  }

  void _cancelRecoveryTimers() {
    _reopenTimer?.cancel();
    _stallTimer?.cancel();
    _stableTimer?.cancel();
  }

  /// Clear pending recovery timers and the failure budget. When [forceRtsp] is
  /// set we also switch back to preferring RTSP (used on explicit user retry).
  void _resetStreamRecovery({bool forceRtsp = false}) {
    _cancelRecoveryTimers();
    _rtspFailures = 0;
    _hlsFailures = 0;
    if (forceRtsp) {
      _useRtsp = true;
      _rtspFellBack = false;
    }
  }

  @override
  void activate() {
    super.activate();
    _isActive = true;
    if (_immersive) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    }
    // Re-open the live stream — the live window has moved on while we were away.
    // Give RTSP a fresh chance; cancel any stale recovery timers first so we
    // don't stack opens (a cause of the old re-connect loop).
    if (_viewMode == _ViewMode.single) {
      _cancelRecoveryTimers();
      _rtspFailures = 0;
      _hlsFailures = 0;
      _openStream();
    }
    for (final p in _gridPlayers.values) {
      p.play();
    }
    if (_viewMode == _ViewMode.ai) _startAiFramePoller();
    _startEventPolling(); // se detiene al salir de la pestaña (ver deactivate)
  }

  @override
  void dispose() {
    _isActive = false;
    _camaras?.removeListener(_alCambiarCamaras);
    _publicador?.removeListener(_alCambiarPublicador);
    WidgetsBinding.instance.removeObserver(this);
    PantallaEncendida.soltar('camara');
    _cancelRecoveryTimers();
    _dejarDeVigilarTransmision();
    _stopAiFramePoller();
    _eventPollTimer?.cancel();
    _playingSub?.cancel();
    _errorSub?.cancel();
    _widthSub?.cancel();
    _logSub?.cancel();
    _player?.dispose();
    for (final p in _gridPlayers.values) {
      p.dispose();
    }
    _aiDio.close();
    _statusDio.close();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) {
      _player?.pause();
      for (final p in _gridPlayers.values) {
        p.pause();
      }
    } else if (state == AppLifecycleState.resumed) {
      if (_isActive && _viewMode == _ViewMode.single) _openStream();
      for (final p in _gridPlayers.values) {
        p.play();
      }
    }
  }

  // ──────────────────────────────────────────────────────────────────────────────
  // Event polling — real-time security alerts from the AI backend
  // ──────────────────────────────────────────────────────────────────────────────

  void _startEventPolling() {
    _eventPollTimer?.cancel();
    if (!mounted || !_isActive) return;
    _lastSeenEventTime = DateTime.now().toUtc().subtract(
      const Duration(seconds: 30),
    );
    _eventPollTimer = Timer.periodic(
      const Duration(seconds: 15),
      (_) => _checkNewEvents(),
    );
  }

  Future<void> _checkNewEvents() async {
    if (!mounted || !_isActive) return;
    // Silent refresh: updates the list in place without blanking the dashboard
    // (which stays alive in the IndexedStack and would otherwise flash/shimmer).
    await context.read<EventProvider>().refreshSilently();
    if (!mounted || !_isActive) return;
    final cameras = context.read<CameraProvider>().cameras;
    final events = context
        .read<EventProvider>()
        .events
        .where(
          (e) =>
              cameras.any((c) => c.id == e.cameraId && c.isSample) ||
              (e.notificationsEnabled &&
                  cameras.any((c) => c.id == e.cameraId && c.notificationsEnabled)),
        )
        .toList();
    if (events.isEmpty) return;

    final newest = events.first;
    final isNew = newest.createdAt.isAfter(_lastSeenEventTime);
    final isAlertable =
        newest.eventType != 'FaceRecognized' &&
        newest.riskLevel != 'None' &&
        newest.riskLevel != 'Low';
    if (!isNew || !isAlertable) return;

    // Advance the watermark regardless, so we don't re-evaluate this event again.
    _lastSeenEventTime = newest.createdAt;

    // Don't stack on top of a banner that's already showing, and respect a
    // per-type client cooldown so the same situation doesn't re-alert rapidly.
    if (_showLiveAlert) return;
    final lastShown = _alertCooldownByType[newest.eventType];
    if (lastShown != null &&
        DateTime.now().difference(lastShown) < _clientAlertCooldown) {
      return;
    }
    _alertCooldownByType[newest.eventType] = DateTime.now();
    HapticFeedback.vibrate();
    if (mounted)
      setState(() {
        _liveAlertEvent = newest;
        _showLiveAlert = true;
      });
  }

  // ──────────────────────────────────────────────────────────────────────────────
  // Stream playback (libmpv)
  // ──────────────────────────────────────────────────────────────────────────────

  /// Load the viewer JWT once so it can be attached to every camera request.
  Future<void> _ensureAuthHeaders() async {
    if (_authHeaders.isNotEmpty) return;
    final token = await AuthStorage().getToken();
    if (token != null && token.isNotEmpty) {
      _authHeaders = {'Authorization': 'Bearer $token'};
    }
  }

  /// Fetch (and cache) the short RTSP read token from the JWT-gated
  /// /ai/stream-token endpoint. The token is what authenticates RTSP reads to
  /// MediaMTX. Cached until ~2 min before expiry. On failure we leave it null so
  /// _resolveStreamUrl skips RTSP and uses the (also-authenticated) HLS path.
  Future<void> _ensureStreamToken() =>
      _tokenFetch ??= _fetchStreamToken().whenComplete(() => _tokenFetch = null);

  Future<void> _fetchStreamToken() async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    if (_streamToken != null && _streamTokenExp - now > 120) return;
    await _ensureAuthHeaders();
    if (!mounted || _authHeaders.isEmpty) return;
    final cam = context.read<CameraProvider>().selectedCamera;
    final hls = cam?.hlsViewUrl;
    if (hls == null || hls.isEmpty) return;
    final host = Uri.parse(hls).host;
    try {
      final resp = await _statusDio.get<Map<String, dynamic>>(
        'https://$host/ai/stream-token',
        options: Options(headers: _authHeaders),
      );
      if (resp.statusCode == 200 && resp.data != null) {
        _streamToken = resp.data!['token'] as String?;
        _streamTokenExp = (resp.data!['exp'] as num?)?.toInt() ?? 0;
        _log('stream token fetched (exp=$_streamTokenExp)');
      }
    } catch (e) {
      _log('stream token fetch failed: $e — will use HLS');
    }
  }

  /// `rtsp://host:8554/key` → `rtsp://viewer:<token>@host:8554/key`
  String _injectRtspToken(String rtsp, String token) {
    final i = rtsp.indexOf('://');
    if (i < 0) return rtsp;
    return '${rtsp.substring(0, i + 3)}viewer:$token@${rtsp.substring(i + 3)}';
  }

  Future<void> _initStream() async {
    final provider = context.read<CameraProvider>();
    await _ensureAuthHeaders();
    if (provider.cameras.isEmpty) await provider.fetchCameras();
    if (!mounted) return;

    // Create the player + controller once; reuse across camera switches.
    if (_player == null) {
      _player = Player(
        configuration: const PlayerConfiguration(
          // Ensure RTSP/RTP are allowed (HLS over http(s) already worked).
          protocolWhitelist: [
            'file',
            'http',
            'https',
            'tcp',
            'tls',
            'crypto',
            'data',
            'rtsp',
            'rtp',
            'udp',
            'rtmp',
            'hls',
          ],
          // Surface mpv's internal warnings (decode errors, RTSP issues) so we
          // can diagnose freezes/black screens via `player.stream.log`.
          logLevel: MPVLogLevel.warn,
        ),
      );
      _videoController = VideoController(
        _player!,
        configuration: cameraVideoConfiguration,
      );
      // Minimal RTSP tuning. We deliberately do NOT set mpv's `cache`/`cache-secs`/
      // readahead here: those made libmpv try to create a file-backed cache that
      // FAILS on Android ("lavf: Failed to create file cache" in the logs), leaving
      // it with no buffer to ride out WiFi jitter → freeze. media_kit's default
      // (memory) buffering is the right thing on mobile. We only force:
      //  - TCP transport (no UDP packet loss → fewer decode errors), and
      //  - aid=no: skip the camera's G711 audio track (we never play camera audio).
      final platform = _player!.platform;
      if (platform is NativePlayer) {
        try {
          await platform.setProperty('rtsp-transport', 'tcp');
          await platform.setProperty('aid', 'no');
        } catch (_) {
          /* property unsupported — ignore, defaults still play */
        }
      }

      // Pipe mpv's internal logs to the console with a grep-able tag.
      _logSub ??= _player!.stream.log.listen((l) {
        _log('mpv[${l.level}] ${l.prefix}: ${l.text.trim()}');
      });
    }

    // Recovery is driven by mpv's OWN play state (this is the version that was
    // stable). If mpv says it's playing, we leave it alone — we do NOT re-open on
    // transient errors or a momentary black frame (that caused a re-connect thrash
    // loop, visible as many RTSP sessions/second in the MediaMTX log).
    _playingSub ??= _player!.stream.playing.listen((playing) {
      if (!mounted) return;
      _log('playing=$playing');
      setState(() {
        _isPlaying = playing;
        if (playing) _error = null;
      });
      if (playing) {
        // «Reproduciendo» no basta: mpv puede quedar así sin decodificar
        // ningún cuadro (p. ej. la sesión del teléfono se reinició) y la
        // pestaña se quedaba en «Conectando…» para siempre. El vigilante
        // sigue armado hasta que llega el primer cuadro.
        if (_hasVideo) _stallTimer?.cancel();
        _reopenTimer?.cancel();
        // Clear the failure budget only after playback SUSTAINS (anti-thrash).
        _stableTimer?.cancel();
        _stableTimer = Timer(const Duration(seconds: 8), () {
          _rtspFailures = 0;
          _hlsFailures = 0;
        });
      } else {
        _stableTimer?.cancel();
        _armStallWatchdog();
      }
    });

    // `width` > 0 means a frame actually decoded. Used ONLY to drop the spinner
    // (so a connected-but-black stream still shows "Conectando…"). It does NOT
    // trigger recovery — that's the play-state listener's job.
    _widthSub ??= _player!.stream.width.listen((w) {
      final hasVideo = (w ?? 0) > 0;
      if (hasVideo != _hasVideo && mounted) {
        _log('width=$w hasVideo=$hasVideo');
        setState(() => _hasVideo = hasVideo);
        if (hasVideo) {
          _stallTimer?.cancel();
        } else {
          _armStallWatchdog();
        }
      }
    });

    // libmpv's error stream fires for benign demux warnings too, so we do NOT
    // re-open here — only the play-state listener recovers, and only on a real stop.
    _errorSub ??= _player!.stream.error.listen((e) => _log('error-stream: $e'));

    // Primera visita a la pestaña justo después de pedir el video de ejemplo:
    // la pantalla nace ahora y no oyó el cambio de cámara, así que el modo IA
    // pedido se aplica aquí.
    final sel = provider.selectedCamera;
    if (sel != null && sel.isSample && provider.abrirEnModoIa) {
      provider.abrirEnModoIa = false;
      _camaraAbierta = sel.id;
      _claveAbierta = sel.streamKey;
      setState(() => _viewMode = _ViewMode.ai);
      _startAiFramePoller();
      return;
    }
    await _openStream();
  }

  /// Live URL for the selected camera: RTSP (low latency) unless we've fallen
  /// back to HLS after repeated RTSP failures.
  String? _resolveStreamUrl() {
    final cam = context.read<CameraProvider>().selectedCamera;
    if (cam == null) return null;
    final rtsp = cam.mediaMtxRtspUrl;
    final hls = cam.hlsViewUrl;
    // Use RTSP only when we hold a valid stream token to authenticate the read;
    // otherwise fall back to the JWT-authenticated HLS path.
    if (_useRtsp && rtsp != null && rtsp.isNotEmpty && _streamToken != null) {
      return _injectRtspToken(rtsp, _streamToken!);
    }
    return (hls != null && hls.isNotEmpty) ? hls : rtsp;
  }

  Future<void> _openStream({String? overrideUrl}) async {
    if (_opening) return; // an open() is already in flight — don't stack them
    // Solo la ultima peticion abre. Esperar el token puede tardar segundos y,
    // mientras, volver a la pestaña, reanudar la app o cambiar de camara
    // piden su propia apertura: sin esto cada una abria al fallar su token,
    // varias por segundo, y la conexion no llegaba a establecerse nunca.
    final generation = ++_openGeneration;
    // Cámara de un celular que nadie transmite: aviso en vez de esperar un
    // video que no va a llegar.
    if (overrideUrl == null && await _comprobarTransmision()) return;
    if (!mounted || generation != _openGeneration) return;
    // Make sure we have a fresh RTSP read token before resolving the URL (cheap
    // when cached). If it can't be fetched, _resolveStreamUrl uses HLS instead.
    if (overrideUrl == null && _useRtsp) await _ensureStreamToken();
    if (!mounted || generation != _openGeneration || _opening) return;
    final url = overrideUrl ?? _resolveStreamUrl();
    _camaraAbierta = context.read<CameraProvider>().selectedCamera?.id;
    _claveAbierta = context.read<CameraProvider>().selectedCamera?.streamKey;
    if (url == null || url.isEmpty) {
      if (mounted)
        setState(() {
          _error = 'no_config';
        });
      return;
    }
    if (_player == null) return;

    _opening = true;
    _hasVideo = false; // new media → no decoded frame yet; show the spinner
    _reopenTimer?.cancel();
    final proto = url.toLowerCase().startsWith('rtsp') ? 'RTSP' : 'HLS';
    _log(
      'openStream $proto url=$url (rtspFails=$_rtspFailures hlsFails=$_hlsFailures)',
    );
    if (mounted) {
      setState(() {
        _error = null;
        _activeProtocol = proto;
      });
    }

    try {
      // play:true starts immediately. libmpv handles the live window and
      // buffering internally. We arm a stall watchdog below in case it never
      // produces a frame (e.g. RTSP refused) so we can fall back.
      await _player!.open(Media(url, httpHeaders: _authHeaders), play: true);
    } catch (e) {
      _log('open() threw: $e');
      _onRecoverableFailure();
    } finally {
      _opening = false;
    }
    // If playback doesn't start within the grace window, recover.
    _armStallWatchdog();
  }

  /// Arm (or re-arm) the stall watchdog. If the stream is not playing when it
  /// fires, we treat it as a failure and recover. Cancelled as soon as the
  /// `playing` stream reports true, so a healthy stream never triggers it.
  void _armStallWatchdog() {
    if (!mounted || !_isActive || _viewMode != _ViewMode.single || _sinTransmision) return;
    _stallTimer?.cancel();
    // Margen para el primer keyframe: 10 s por RTSP y 20 s por HLS, que en
    // frío tarda más. Solo se recupera si no hay NINGÚN cuadro decodificado:
    // un stream que muestra video nunca se reabre (eso causaba el bucle).
    final gracia = Duration(seconds: _useRtsp ? 10 : 20);
    _stallTimer = Timer(gracia, () {
      if (!mounted || !_isActive || _viewMode != _ViewMode.single || _sinTransmision) return;
      if (_isPlaying && _hasVideo) return; // hay video: no tocar
      _onRecoverableFailure();
    });
  }

  /// A genuine, sustained failure. Counts toward the protocol's failure budget;
  /// RTSP falls back to HLS after 3, HLS surfaces a hard error after several.
  void _onRecoverableFailure() {
    if (!mounted || !_isActive || _viewMode != _ViewMode.single || _sinTransmision) return;
    _log(
      'recoverableFailure (useRtsp=$_useRtsp, playing=$_isPlaying, hasVideo=$_hasVideo)',
    );

    if (_useRtsp) {
      _rtspFailures++;
      // Drop the cached stream token so the next attempt fetches a fresh one —
      // covers the case where RTSP failed because the token expired.
      _streamToken = null;
      if (_rtspFailures >= 3) {
        // RTSP can't sustain here (firewall / network) — fall back to HLS.
        _log('RTSP failed 3x → falling back to HLS');
        _useRtsp = false;
        _rtspFellBack = true;
        _rtspFailures = 0;
      }
      _reopenSoon();
      return;
    }

    _hlsFailures++;
    if (_hlsFailures > 6) {
      if (mounted)
        setState(() {
          _error = 'stream_error';
        });
      _hlsFailures = 0;
      return;
    }
    _reopenSoon();
  }

  void _reopenSoon() {
    _stallTimer?.cancel();
    _reopenTimer?.cancel();
    if (mounted)
      setState(() {
        _error = null;
      });
    _reopenTimer = Timer(const Duration(milliseconds: 1200), () {
      if (mounted && _isActive && _viewMode == _ViewMode.single) _openStream();
    });
  }

  // ──────────────────────────────────────────────────────────────────────────────
  // AI view — polls annotated JPEG frames from the Python backend
  // ──────────────────────────────────────────────────────────────────────────────

  void _startAiFramePoller() {
    _aiFrameTimer?.cancel();
    final generation = ++_aiPollGeneration;
    final cam = context.read<CameraProvider>().selectedCamera;
    final camId = cam?.id;
    if (camId == null) return;
    final hls = cam?.hlsViewUrl;
    final host = (hls != null && hls.isNotEmpty)
        ? Uri.parse(hls).host
        : 'localhost';
    // Annotated frames now go through the authenticated nginx proxy (/ai/…),
    // not the raw :5050 frame server (which is loopback-only on the VM).
    final url = buildAiFrameUrl('https://$host/ai', camId);
    final statusUrl = 'https://$host/ai/status/$camId';
    _log('AI poller start → $url');
    var frameInFlight = false;
    var gotFirstFrame = false;
    var loggedErr = false;
    _aiFrameTimer = Timer.periodic(const Duration(milliseconds: 200), (
      _,
    ) async {
      // Skip if a request is still in flight so slow frames don't pile up.
      if (!mounted || frameInFlight) return;
      frameInFlight = true;
      try {
        final resp = await _aiDio.get<List<int>>(
          url,
          options: Options(
            headers: {
              ..._authHeaders,
              'Cache-Control': 'no-cache, no-store',
              'Pragma': 'no-cache',
            },
          ),
        );
        if (resp.statusCode == 200 &&
            resp.data != null &&
            mounted &&
            generation == _aiPollGeneration &&
            context.read<CameraProvider>().selectedCamera?.id == camId) {
          if (!gotFirstFrame) {
            gotFirstFrame = true;
            _log('AI first frame ok (${resp.data!.length}B)');
          }
          setState(() {
            _aiFrame = Uint8List.fromList(resp.data!);
          });
        }
      } catch (e) {
        if (!loggedErr) {
          loggedErr = true;
          _log('AI frame fetch FAILED: $e');
        }
      } finally {
        frameInFlight = false;
      }
    });
    // Status banner — lower frequency than the frame poller.
    _aiStatusTimer = Timer.periodic(const Duration(milliseconds: 600), (
      _,
    ) async {
      if (!mounted) return;
      try {
        final resp = await _statusDio.get<Map<String, dynamic>>(
          statusUrl,
          options: Options(headers: _authHeaders),
        );
        if (resp.statusCode == 200 && resp.data != null && mounted) {
          final ts = resp.data!['ts'];
          if (ts != _aiUltimoTs) {
            _aiUltimoTs = ts;
            _aiTsCambio = DateTime.now();
          }
          setState(() => _aiStatus = resp.data);
        }
      } catch (_) {
        /* backend not ready — keep polling */
      }
    });
    // Cámara de un celular: si nadie la transmite, aviso en vez de
    // «Conectando con la IA…» para siempre.
    if (cam?.isMobileWebRtc ?? false) {
      unawaited(_comprobarTransmision());
      _vigilarTransmision();
    }
  }

  void _stopAiFramePoller() {
    _aiPollGeneration++;
    _aiFrameTimer?.cancel();
    _aiFrameTimer = null;
    _aiStatusTimer?.cancel();
    _aiStatusTimer = null;
    _aiFrame = null;
    _aiStatus = null;
    _aiUltimoTs = null;
    _aiTsCambio = null;
  }

  /// La IA no actualiza su estado hace rato: está reconectando con la cámara.
  bool get _aiDesactualizada =>
      _aiTsCambio != null &&
      DateTime.now().difference(_aiTsCambio!) > const Duration(seconds: 6);

  // ──────────────────────────────────────────────────────────────────────────────
  // Screenshot (captures the decoded video frame directly via libmpv)
  // ──────────────────────────────────────────────────────────────────────────────

  Future<void> _takeScreenshot() async {
    if (_savingScreenshot) return;
    setState(() => _savingScreenshot = true);
    try {
      Uint8List? bytes;
      if (_viewMode == _ViewMode.ai) {
        bytes = _aiFrame;
      } else {
        bytes = await _player?.screenshot();
      }
      if (bytes == null) {
        // Todavía no hay imagen (el video sigue cargando): no es un error.
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(context.l10n.screenshotNoFrame)),
          );
        }
        return;
      }
      final name =
          'vigishield_${DateFormat('yyyyMMdd_HHmmss').format(DateTime.now())}';
      await Gal.putImageBytes(bytes, name: name);
      _uploadScreenshotToR2(bytes); // best-effort cloud backup (R2)
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              context.l10n.screenshotSaved,
              style: GoogleFonts.inter(color: Colors.white),
            ),
            backgroundColor: AppColorsOscuros.safeGreen,
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
            ),
            duration: const Duration(seconds: 2),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              context.l10n.screenshotError(e.toString()),
              style: GoogleFonts.inter(color: Colors.white),
            ),
            backgroundColor: AppColorsOscuros.alertRed,
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
            ),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _savingScreenshot = false);
    }
  }

  /// Best-effort: also push the screenshot to the cloud bucket (R2) via the
  /// backend. Fire-and-forget — never blocks or surfaces errors to the user.
  Future<void> _uploadScreenshotToR2(Uint8List bytes) async {
    try {
      final api = context.read<ApiClient>();
      final form = FormData.fromMap({
        'file': MultipartFile.fromBytes(
          bytes,
          filename:
              'vigishield_${DateFormat('yyyyMMdd_HHmmss').format(DateTime.now())}.jpg',
        ),
      });
      await api.postMultipart('/api/media/screenshot', form);
      _log('screenshot uploaded to R2');
    } catch (e) {
      _log('screenshot R2 upload skipped: $e');
    }
  }

  // ──────────────────────────────────────────────────────────────────────────────
  // Camera switching / grid / retry
  // ──────────────────────────────────────────────────────────────────────────────

  Future<void> _switchCamera(int index) async {
    context.read<CameraProvider>().selectCamera(index);
    _stopAiFramePoller();
    _resetStreamRecovery(
      forceRtsp: true,
    ); // try low-latency RTSP for new camera
    await _openStream();
    if (_viewMode == _ViewMode.ai) _startAiFramePoller();
  }

  Future<void> _retry() async {
    _resetStreamRecovery(forceRtsp: true); // give RTSP another chance
    await context.read<CameraProvider>().fetchCameras();
    if (!mounted) return;
    await _openStream();
  }

  /// Force a fresh RTSP attempt (tapped from the debug badge). Useful after
  /// opening a firewall port — the stream may have latched onto HLS.
  Future<void> _forceRtsp() async {
    _resetStreamRecovery(forceRtsp: true);
    await _openStream();
  }

  Future<void> _enterGridMode() async {
    final cameras = context.read<CameraProvider>().cameras;
    await _ensureAuthHeaders();
    setState(() => _viewMode = _ViewMode.grid);
    for (final cam in cameras) {
      // Authenticated HLS (via nginx). RTSP is no longer used as a viewer path.
      final url = (cam.hlsViewUrl?.isNotEmpty ?? false)
          ? cam.hlsViewUrl!
          : cam.mediaMtxRtspUrl;
      if (url == null || url.isEmpty || _gridPlayers.containsKey(cam.id))
        continue;
      final p = Player();
      if (p.platform is NativePlayer) {
        final np = p.platform as NativePlayer;
        await np.setProperty('rtsp-transport', 'tcp');
        await np.setProperty('aid', 'no');
      }
      _gridPlayers[cam.id] = p;
      _gridControllers[cam.id] = VideoController(
        p,
        configuration: cameraVideoConfiguration,
      );
      try {
        await p.open(Media(url, httpHeaders: _authHeaders), play: true);
      } catch (_) {
        /* cell shows spinner */
      }
      if (mounted) setState(() {});
    }
  }

  void _exitGridMode(int cameraIndex) {
    context.read<CameraProvider>().selectCamera(cameraIndex);
    setState(() => _viewMode = _ViewMode.single);
    _resetStreamRecovery();
    _openStream();
  }

  void _toggleAiView() {
    if (_viewMode == _ViewMode.ai) {
      // Back to live — re-open the stream (it was stopped to free the phone for
      // the AI frame poll). The play-state watchdog handles a slow first frame.
      _stopAiFramePoller();
      setState(() => _viewMode = _ViewMode.single);
      _resetStreamRecovery();
      _openStream();
    } else {
      // Entering AI: STOP the live RTSP player so it doesn't compete with the AI
      // frame poll (decode + bandwidth) — that contention was making the AI
      // stream fail to load. stop() fully releases the RTSP session.
      _cancelRecoveryTimers();
      _player?.stop();
      _stopAiFramePoller();
      _aiFrame = null;
      setState(() => _viewMode = _ViewMode.ai);
      _startAiFramePoller();
    }
  }

  void _toggleFullscreen() {
    setState(() => _immersive = !_immersive);
    context.read<UiProvider>().setCameraFullscreen(_immersive);
    SystemChrome.setEnabledSystemUIMode(
      _immersive ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge,
    );
  }

  /// Cámara seleccionada ahora mismo (puede ser null si aún no hay ninguna).
  /// Cupo del servidor (beta): si la cámara está en cola o la bloqueó el
  /// administrador, se tapa el video y se detiene el reproductor.
  Widget _conCupo(Widget contenido) {
    final cam = context.watch<CameraProvider>().selectedCamera;
    if (cam == null) return contenido;
    return GuardiaCupo(
      cam: cam,
      alCambiar: (tapado) {
        if (!mounted) return;
        if (tapado) {
          _cancelRecoveryTimers();
          unawaited(_player?.stop());
        } else if (_isActive && _viewMode == _ViewMode.single) {
          _openStream();
        }
      },
      child: contenido,
    );
  }

  CameraConfigModel? get camSeleccionada =>
      context.read<CameraProvider>().selectedCamera;

  /// ¿La cámara que se está viendo la publica ESTE teléfono?
  ///
  /// Solo entonces se puede tocar su linterna: desde otro dispositivo no hay
  /// forma de alcanzar ese hardware.
  bool get _esCamaraDeEsteDispositivo {
    final cam = camSeleccionada;
    if (cam == null || !cam.isMobileWebRtc) return false;
    final pub = context.read<MobileCameraPublisher?>();
    return pub != null && pub.isPublishing && pub.cameraId == cam.id;
  }

  Future<void> _alternarLinterna() async {
    final publisher = context.read<MobileCameraPublisher?>();
    if (publisher == null) return;
    final valor = !publisher.torchEnabled;
    try {
      await publisher.setTorch(valor);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Este dispositivo no tiene linterna en esta cámara.'),
          ),
        );
      }
    }
  }

  void _showCameraSettings() {
    final camId = context.read<CameraProvider>().selectedCamera?.id;
    if (camId == null) return;
    showModalBottomSheet(
      context: context,
      backgroundColor: AppColorsOscuros.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      isScrollControlled: true,
      builder: (_) => _CameraSettingsSheet(cameraId: camId),
    );
  }

  // ──────────────────────────────────────────────────────────────────────────────
  // Build
  // ──────────────────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    context.watch<MobileCameraPublisher?>();
    return OrientationBuilder(
      builder: (context, orientation) {
        final isLandscape = orientation == Orientation.landscape;
        return Scaffold(
          backgroundColor: Colors.black,
          body: switch (_viewMode) {
            _ViewMode.grid => _buildGrid(isLandscape),
            _ViewMode.ai => _buildAiView(isLandscape),
            _ViewMode.single => _buildSingle(isLandscape),
          },
        );
      },
    );
  }

  // ── Single view ─────────────────────────────────────────────────────────────

  Widget _buildSingle(bool isLandscape) {
    return Stack(
      fit: StackFit.expand,
      children: [
        _conCupo(_buildSingleContent()),
        ServidorVideoCaido(camara: camSeleccionada),
        if (!_immersive) _buildTopBar(isLandscape),
        if (!_immersive) _buildBottomBar(isLandscape),
        if (_immersive) _buildFullscreenExit(isLandscape),
        if (_showLiveAlert && _liveAlertEvent != null)
          _AlertBanner(
            event: _liveAlertEvent!,
            onDismiss: () => setState(() => _showLiveAlert = false),
          ),
      ],
    );
  }

  /// Small floating button shown in immersive mode to restore the bars.
  Widget _buildFullscreenExit(bool isLandscape) {
    return Positioned(
      top: (isLandscape ? 10 : MediaQuery.of(context).padding.top + 8),
      right: 12,
      child: SafeArea(
        child: _IconBtn(
          icon: Icons.fullscreen_exit,
          tooltip: context.l10n.tipExitFullscreen,
          onTap: _toggleFullscreen,
        ),
      ),
    );
  }

  Widget _buildSingleContent() {
    if (_sinTransmision) return _buildAvisoTransmision();
    if (_error == 'no_config') return _buildNotConfigured();
    if (_error == 'stream_error') return _buildStreamError();

    final ctrl = _videoController;
    return Stack(
      fit: StackFit.expand,
      children: [
        if (ctrl != null)
          InteractiveViewer(
            minScale: 1.0,
            maxScale: 4.0,
            child: Video(
              controller: ctrl,
              controls: NoVideoControls,
              fit: BoxFit.contain,
              fill: Colors.black,
            ),
          ),
        // Connecting overlay — shown until a real video frame is actually decoded
        // (width > 0). mpv reports playing=true before the first keyframe arrives,
        // so gating only on _hasVideo covers the black gap on a fresh connect.
        if (!_hasVideo && _error == null)
          Container(
            color: Colors.black.withAlpha(140),
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  VsCargando(
                    color: AppColorsOscuros.accent,
                  ),
                  const SizedBox(height: 16),
                  Text(
                    context.l10n.connecting,
                    style: TextStyle(
                      color: AppColorsOscuros.textSecondary,
                      fontSize: 13,
                    ),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }

  // ── AI view ─────────────────────────────────────────────────────────────────

  Widget _buildAiView(bool isLandscape) {
    return Stack(
      fit: StackFit.expand,
      children: [
        _conCupo(_buildAiContent()),
        ServidorVideoCaido(camara: camSeleccionada),
        if (!_immersive) _buildTopBar(isLandscape, aiMode: true),
        // Live detection status banner (activity + suspicious flag + chips).
        // Con la cámara desactivada el estado es el último que quedó: se oculta.
        if (_aiStatus != null &&
            !_sinTransmision &&
            (context.watch<CameraProvider>().selectedCamera?.isActive ?? true))
          Positioned(
            top: _immersive
                ? (isLandscape ? 12 : MediaQuery.of(context).padding.top + 12)
                : (isLandscape ? 12 : MediaQuery.of(context).padding.top + 12) +
                      40,
            left: 12,
            right: 12,
            child: _AiStatusBanner(status: _aiStatus!),
          ),
        if (!_immersive) _buildBottomBar(isLandscape),
        if (_immersive) _buildFullscreenExit(isLandscape),
        if (_showLiveAlert && _liveAlertEvent != null)
          _AlertBanner(
            event: _liveAlertEvent!,
            onDismiss: () => setState(() => _showLiveAlert = false),
          ),
      ],
    );
  }

  /// La cámara es un celular y nadie la transmite.
  Widget _buildAvisoTransmision() {
    final cam = camSeleccionada;
    final pub = context.watch<MobileCameraPublisher?>();
    final isPrimary = context.watch<AuthProvider>().user?.isPrimary ?? false;
    return AvisoSinTransmision(
      puedeTransmitir: isPrimary && pub != null,
      arrancando: cam != null && pub != null && pub.cameraId == cam.id && pub.isStarting,
      error: _errorTransmitir,
      onTransmitir: _transmitirAqui,
    );
  }

  Widget _buildAiDisabled(CameraConfigModel cam) {
    final l10n = context.l10n;
    final provider = context.watch<CameraProvider>();
    final isPrimary = context.watch<AuthProvider>().user?.isPrimary ?? false;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.visibility_off_outlined,
                color: AppColorsOscuros.textSecondary, size: 44),
            const SizedBox(height: 16),
            Text(
              l10n.aiDisabledTitle,
              textAlign: TextAlign.center,
              style: GoogleFonts.inter(
                color: AppColorsOscuros.textPrimary,
                fontSize: 16,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              isPrimary ? l10n.aiDisabledBody : '${l10n.aiDisabledBody}\n${l10n.aiDisabledAskPrimary}',
              textAlign: TextAlign.center,
              style: GoogleFonts.inter(color: AppColorsOscuros.textSecondary, fontSize: 12),
            ),
            if (isPrimary) ...[
              const SizedBox(height: 20),
              FilledButton.icon(
                onPressed: provider.isSaving
                    ? null
                    : () async {
                        final ok = await context.read<CameraProvider>().setActive(cam.id, true);
                        if (!mounted) return;
                        if (ok) {
                          // Fuera el cuadro congelado: se muestra «Conectando…»
                          // hasta que la IA vuelva a enviar cuadros.
                          setState(() {
                            _aiFrame = null;
                            _aiStatus = null;
                          });
                        } else {
                          ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(content: Text(l10n.aiEnableFailed)));
                        }
                      },
                icon: provider.isSaving
                    ? const SizedBox(
                        width: 16, height: 16,
                        child: VsCargando(color: Colors.white))
                    : const Icon(Icons.power_settings_new, size: 18),
                label: Text(l10n.aiDisabledAction),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildAiContent() {
    // Cámara desactivada: el video en vivo sigue (no cuesta CPU en el
    // servidor), pero la IA no la procesa y el último cuadro anotado se queda
    // congelado. En vez de mostrar ese cuadro viejo, se explica y se ofrece
    // activarla aquí mismo.
    final cam = context.watch<CameraProvider>().selectedCamera;
    if (cam != null && !cam.isActive) return _buildAiDisabled(cam);
    if (_sinTransmision) return _buildAvisoTransmision();
    final frame = _aiFrame;
    if (frame != null) {
      final viejo = _aiDesactualizada;
      return Stack(
        fit: StackFit.expand,
        children: [
          InteractiveViewer(
            minScale: 1.0,
            maxScale: 4.0,
            // Sin key por fotograma: recrearía el visor en cada imagen (zoom
            // reiniciado y parpadeo). MemoryImage ya se refresca con bytes nuevos.
            child: Opacity(
              opacity: viejo ? 0.4 : 1,
              child: Image.memory(frame, fit: BoxFit.contain, gaplessPlayback: true),
            ),
          ),
          if (viejo)
            Center(
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                decoration: BoxDecoration(
                  color: Colors.black.withAlpha(180),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox(
                      width: 16,
                      height: 16,
                      child: VsCargando(color: AppColorsOscuros.accent),
                    ),
                    const SizedBox(width: 10),
                    Text(
                      context.l10n.aiReconnecting,
                      style: GoogleFonts.inter(color: Colors.white, fontSize: 13),
                    ),
                  ],
                ),
              ),
            ),
        ],
      );
    }
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            VsCargando(
              color: AppColorsOscuros.accent,
            ),
            const SizedBox(height: 20),
            Text(
              context.l10n.aiConnecting,
              style: GoogleFonts.inter(
                color: AppColorsOscuros.textPrimary,
                fontSize: 16,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              context.l10n.aiHint,
              textAlign: TextAlign.center,
              style: GoogleFonts.inter(
                color: AppColorsOscuros.textSecondary,
                fontSize: 12,
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ── Top bar ─────────────────────────────────────────────────────────────────

  Widget _buildTopBar(bool isLandscape, {bool aiMode = false}) {
    final provider = context.watch<CameraProvider>();
    final sel = provider.selectedCamera;
    final esEjemplo = sel?.isSample ?? false;
    final camName = esEjemplo
        ? '${context.l10n.sampleVideo}: ${sel!.sampleTitleFor(english: context.l10n.localeCode == 'en') ?? ''}'
        : sel?.name;
    final hasMultiple = provider.cameras.length > 1;

    return Positioned(
      top: 0,
      left: 0,
      right: 0,
      child: Container(
        padding: EdgeInsets.only(
          top: isLandscape ? 12 : MediaQuery.of(context).padding.top + 12,
          left: 16,
          right: 16,
          bottom: 16,
        ),
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Colors.black.withAlpha(191), Colors.transparent],
          ),
        ),
        child: Row(
          children: [
            if (aiMode)
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 5,
                ),
                decoration: BoxDecoration(
                  color: AppColorsOscuros.accent.withAlpha(220),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  context.l10n.aiDetection,
                  style: GoogleFonts.inter(
                    color: AppColorsOscuros.onAccent,
                    fontSize: 9,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 1,
                  ),
                ),
              )
            else ...[
              _LiveBadge(isLive: _isPlaying),
              const SizedBox(width: 6),
              // Debug protocol tag — tap to force a fresh RTSP attempt.
              if (!(context.watch<ModoApp?>() ?? ModoApp.instance).soloVideo) // modo simple: sin datos técnicos
              _ProtocolTag(
                protocol: _activeProtocol,
                fellBack: _rtspFellBack,
                onTap: _forceRtsp,
              ),
            ],
            const SizedBox(width: 10),
            if (camName != null)
              Expanded(
                child: Text(
                  camName,
                  overflow: TextOverflow.ellipsis,
                  style: GoogleFonts.inter(
                    color: Colors.white70,
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              )
            else
              const Spacer(),
            if (hasMultiple && !aiMode && !esEjemplo) ...[
              const SizedBox(width: 8),
              _IconBtn(
                icon: Icons.grid_view_rounded,
                tooltip: 'Ver todas',
                onTap: _enterGridMode,
              ),
              const SizedBox(width: 8),
            ],
            if (esEjemplo) ...[
              const SizedBox(width: 8),
              _IconBtn(
                icon: Icons.skip_next_rounded,
                tooltip: context.l10n.sampleAnother,
                onTap: _otroEjemplo,
              ),
              const SizedBox(width: 8),
              _IconBtn(
                icon: Icons.stop_rounded,
                tooltip: context.l10n.sampleStop,
                onTap: () => context.read<CameraProvider>().terminarEjemplo(),
              ),
              const SizedBox(width: 10),
            ],
            StreamBuilder(
              stream: _clock,
              // En el video de ejemplo, el tiempo que le queda a la sesión.
              builder: (_, __) => Text(
                esEjemplo
                    ? _mmss(sel!.sampleRemaining)
                    : DateFormat('HH:mm:ss').format(DateTime.now()),
                style: GoogleFonts.robotoMono(
                  color: Colors.white,
                  fontSize: 16,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  static String _mmss(Duration d) =>
      '${d.inMinutes}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';

  Future<void> _otroEjemplo() async {
    final ok = await context.read<CameraProvider>().iniciarEjemplo(otro: true);
    if (!ok && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(context.l10n.sampleError)),
      );
    }
  }

  // ── Bottom bar ──────────────────────────────────────────────────────────────

  Widget _buildBottomBar(bool isLandscape) {
    final l10n = context.l10n;
    final provider = context.watch<CameraProvider>();
    final cameras = provider.cameras;
    final selectedIdx = cameras.isEmpty
        ? 0
        : cameras.indexOf(provider.selectedCamera ?? cameras.first);

    return Positioned(
      bottom: 0,
      left: 0,
      right: 0,
      child: Container(
        padding: EdgeInsets.only(
          bottom: isLandscape ? 12 : MediaQuery.of(context).padding.bottom + 12,
          top: 16,
          left: 14,
          right: 14,
        ),
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.bottomCenter,
            end: Alignment.topCenter,
            colors: [Colors.black.withAlpha(191), Colors.transparent],
          ),
        ),
        child: Row(
          children: [
            if (cameras.length > 1)
              Expanded(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: List.generate(cameras.length, (i) {
                      final selected = i == selectedIdx;
                      return GestureDetector(
                        onTap: () => _switchCamera(i),
                        child: AnimatedContainer(
                          duration: const Duration(milliseconds: 180),
                          margin: const EdgeInsets.only(right: 8),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 7,
                          ),
                          decoration: BoxDecoration(
                            color: selected
                                ? AppColorsOscuros.accent
                                : Colors.white.withAlpha(46),
                            borderRadius: BorderRadius.circular(20),
                            border: Border.all(
                              color: selected
                                  ? AppColorsOscuros.accent
                                  : Colors.white24,
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                cameras[i].isSample
                                    ? Icons.movie_outlined
                                    : Icons.videocam_outlined,
                                color: selected ? AppColorsOscuros.onAccent : Colors.white70,
                                size: 13,
                              ),
                              const SizedBox(width: 5),
                              Text(
                                cameras[i].isSample ? l10n.sampleVideo : cameras[i].name,
                                style: GoogleFonts.inter(
                                  color: selected
                                      ? AppColorsOscuros.onAccent
                                      : Colors.white70,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    }),
                  ),
                ),
              )
            else
              const Spacer(),
            const SizedBox(width: 8),
            if (!(provider.selectedCamera?.sinIa ?? false)) ...[ // retransmisión sin IA: no hay vista IA
            _IconBtn(
              icon: _viewMode == _ViewMode.ai
                  ? Icons.videocam_outlined
                  : Icons.psychology_outlined,
              tooltip: _viewMode == _ViewMode.ai
                  ? l10n.tipLiveView
                  : l10n.tipAiView,
              onTap: _toggleAiView,
            ),
            const SizedBox(width: 8),
            ],
            if (_error == null) ...[
              _IconBtn(
                icon: _savingScreenshot
                    ? Icons.hourglass_bottom_outlined
                    : Icons.camera_alt_outlined,
                tooltip: l10n.tipScreenshot,
                onTap: _takeScreenshot,
              ),
              const SizedBox(width: 8),
              _IconBtn(
                icon: Icons.fullscreen,
                tooltip: l10n.tipFullscreen,
                onTap: _toggleFullscreen,
              ),
              const SizedBox(width: 8),
            ],
            // Una camara de telefono no tiene ajustes de imagen por CGI. Si es
            // ESTE dispositivo el que transmite, en su lugar va la linterna; si
            // transmite otro, no se muestra nada: desde aqui no hay forma de
            // tocar su hardware.
            if (_esCamaraDeEsteDispositivo &&
                (context.read<MobileCameraPublisher?>()?.hasTorch ??
                    false)) ...[
              _IconBtn(
                icon:
                    (context.read<MobileCameraPublisher?>()?.torchEnabled ??
                        false)
                    ? Icons.flashlight_on
                    : Icons.flashlight_off,
                tooltip:
                    (context.read<MobileCameraPublisher?>()?.torchEnabled ??
                        false)
                    ? 'Apagar linterna'
                    : 'Encender linterna',
                onTap: _alternarLinterna,
              ),
              const SizedBox(width: 8),
            ] else if (!(camSeleccionada?.isMobileWebRtc ?? false) &&
                !(camSeleccionada?.isSample ?? false) &&
                !(context.watch<ModoApp?>() ?? ModoApp.instance).soloVideo) ...[ // modo simple: sin ajustes de imagen
              _IconBtn(
                icon: Icons.tune_outlined,
                tooltip: l10n.tipCameraSettings,
                onTap: _showCameraSettings,
              ),
              const SizedBox(width: 8),
            ],
            _IconBtn(
              icon: Icons.refresh,
              tooltip: l10n.tipReconnect,
              onTap: _retry,
            ),
          ],
        ),
      ),
    );
  }

  // ── Grid view ───────────────────────────────────────────────────────────────

  Widget _buildGrid(bool isLandscape) {
    final cameras = context.watch<CameraProvider>().cameras;
    return Stack(
      children: [
        SafeArea(
          child: Column(
            children: [
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 10,
                ),
                color: Colors.black,
                child: Row(
                  children: [
                    Icon(
                      Icons.grid_view_rounded,
                      color: AppColorsOscuros.accent,
                      size: 18,
                    ),
                    const SizedBox(width: 8),
                    Text(
                      context.l10n.allCameras,
                      style: GoogleFonts.inter(
                        color: AppColorsOscuros.textPrimary,
                        fontWeight: FontWeight.w600,
                        fontSize: 14,
                      ),
                    ),
                    const Spacer(),
                    _IconBtn(
                      icon: Icons.close,
                      tooltip: context.l10n.tipExitGrid,
                      onTap: () {
                        setState(() => _viewMode = _ViewMode.single);
                        _resetStreamRecovery();
                        _openStream();
                      },
                    ),
                  ],
                ),
              ),
              Expanded(
                child: _GridLayout(
                  cameras: cameras,
                  controllers: _gridControllers,
                  onTap: _exitGridMode,
                ),
              ),
            ],
          ),
        ),
        ServidorVideoCaido(camara: cameras.isEmpty ? null : cameras.first),
      ],
    );
  }

  // ── Error states ─────────────────────────────────────────────────────────────

  Widget _buildNotConfigured() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.videocam_off_outlined,
              color: AppColorsOscuros.textSecondary,
              size: 56,
            ),
            const SizedBox(height: 20),
            Text(
              context.l10n.noCameras,
              textAlign: TextAlign.center,
              style: GoogleFonts.inter(
                color: AppColorsOscuros.textPrimary,
                fontSize: 18,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              context.l10n.noCamerasHint,
              textAlign: TextAlign.center,
              style: GoogleFonts.inter(
                color: AppColorsOscuros.textSecondary,
                fontSize: 13,
              ),
            ),
            const SizedBox(height: 24),
            if (!(context.read<ModoApp?>() ?? ModoApp.instance).soloVideo) // modo simple: no agrega cámaras
            _ActionChip(
              icon: Icons.add_circle_outline,
              label: context.l10n.addCamera,
              onTap: () => context.push('/settings/cameras'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildStreamError() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.signal_wifi_off_outlined,
              color: AppColorsOscuros.alertRed,
              size: 56,
            ),
            const SizedBox(height: 20),
            Text(
              context.l10n.streamUnavailable,
              style: GoogleFonts.inter(
                color: AppColorsOscuros.textPrimary,
                fontSize: 18,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              context.l10n.streamUnavailableHint,
              textAlign: TextAlign.center,
              style: GoogleFonts.inter(
                color: AppColorsOscuros.textSecondary,
                fontSize: 13,
              ),
            ),
            const SizedBox(height: 24),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                _ActionChip(
                  icon: Icons.refresh,
                  label: context.l10n.retry,
                  onTap: _retry,
                ),
                if (!(context.read<ModoApp?>() ?? ModoApp.instance).soloVideo) ...[ // modo simple: no configura cámaras
                const SizedBox(width: 10),
                _ActionChip(
                  icon: Icons.settings_outlined,
                  label: context.l10n.navSettings,
                  onTap: () => context.push('/settings/cameras'),
                ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }
}

// ── Camera settings bottom sheet ─────────────────────────────────────────────

class _CameraSettingsSheet extends StatefulWidget {
  final String cameraId;
  const _CameraSettingsSheet({required this.cameraId});

  @override
  State<_CameraSettingsSheet> createState() => _CameraSettingsSheetState();
}

class _CameraSettingsSheetState extends State<_CameraSettingsSheet> {
  bool _loading = true;
  bool _saving = false;
  String? _error;

  // Image
  double _brightness = 50, _contrast = 50, _saturation = 50, _sharpness = 50;
  bool _wdr = false;
  String _night = 'auto'; // auto | open | close
  // Video
  int _bitrate = 2048, _fps = 25, _gop = 50;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  /// Qué decirle al usuario cuando no se pudo leer la cámara: cambiar de wifi
  /// y corregir las credenciales son arreglos distintos.
  bool _credencialesMal = false;

  Future<void> _load() async {
    final cams = context.read<CameraProvider>();
    final m = await cams.loadCameraControls(widget.cameraId);
    if (!mounted) return;
    if (m == null) {
      setState(() {
        _loading = false;
        _credencialesMal =
            cams.lastControlFailure == CameraControlFailure.badCredentials;
        _error = 'sin lectura';
      });
      return;
    }
    double d(String k, double f) => double.tryParse(m[k] ?? '') ?? f;
    int i(String k, int f) => int.tryParse(m[k] ?? '') ?? f;
    setState(() {
      _loading = false;
      _brightness = d('brightness', 50);
      _contrast = d('contrast', 50);
      _saturation = d('saturation', 50);
      _sharpness = d('sharpness', 50);
      _wdr = (m['wdr'] ?? 'off') == 'on';
      _night = (m['infraredstat'] ?? 'auto');
      _bitrate = i('bps', 2048);
      _fps = i('fps', 25);
      _gop = i('gop', 50);
    });
  }

  Future<void> _save() async {
    setState(() => _saving = true);
    final settings = <String, String>{
      'brightness': _brightness.round().toString(),
      'contrast': _contrast.round().toString(),
      'saturation': _saturation.round().toString(),
      'sharpness': _sharpness.round().toString(),
      'wdr': _wdr ? 'on' : 'off',
      'infraredstat': _night,
      'bps': _bitrate.toString(),
      'fps': _fps.toString(),
      'gop': _gop.toString(),
    };
    final cams = context.read<CameraProvider>();
    final ok = await cams.applyCameraControls(widget.cameraId, settings);
    final fallo = cams.lastControlFailure;
    if (!mounted) return;
    setState(() => _saving = false);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          ok
              ? context.l10n.settingsApplied
              : (fallo == CameraControlFailure.badCredentials
                    ? context.l10n.cameraSettingsBadCredentials
                    : context.l10n.cameraSettingsLanOnly),
          style: GoogleFonts.inter(color: Colors.white),
        ),
        backgroundColor: ok ? AppColorsOscuros.safeGreen : AppColorsOscuros.alertRed,
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      ),
    );
    if (ok) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return DraggableScrollableSheet(
      initialChildSize: 0.88,
      minChildSize: 0.5,
      maxChildSize: 0.95,
      expand: false,
      builder: (_, ctrl) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20),
        child: ListView(
          controller: ctrl,
          children: [
            const SizedBox(height: 12),
            Center(
              child: Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: AppColorsOscuros.textMuted,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            const SizedBox(height: 18),
            Row(
              children: [
                Icon(Icons.tune, color: AppColorsOscuros.accent, size: 20),
                const SizedBox(width: 8),
                Text(
                  l10n.cameraSettings,
                  style: GoogleFonts.inter(
                    color: AppColorsOscuros.textPrimary,
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              l10n.cameraSettingsHint,
              style: GoogleFonts.inter(
                color: AppColorsOscuros.textSecondary,
                fontSize: 13,
              ),
            ),
            const SizedBox(height: 18),

            if (_loading)
              Padding(
                padding: EdgeInsets.symmetric(vertical: 40),
                child: Center(
                  child: VsCargando(
                    color: AppColorsOscuros.accent,
                  ),
                ),
              )
            else if (_error != null)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 30),
                child: Column(
                  children: [
                    Icon(
                      _credencialesMal
                          ? Icons.lock_outline
                          : Icons.wifi_off_outlined,
                      color: AppColorsOscuros.warningAmber,
                      size: 40,
                    ),
                    const SizedBox(height: 12),
                    Text(
                      _credencialesMal
                          ? l10n.cameraSettingsBadCredentials
                          : l10n.cameraSettingsLanOnly,
                      textAlign: TextAlign.center,
                      style: GoogleFonts.inter(
                        color: AppColorsOscuros.textSecondary,
                        fontSize: 13,
                        height: 1.4,
                      ),
                    ),
                    const SizedBox(height: 16),
                    _ActionChip(
                      icon: Icons.refresh,
                      label: l10n.retry,
                      onTap: () {
                        setState(() {
                          _loading = true;
                          _error = null;
                          _credencialesMal = false;
                        });
                        _load();
                      },
                    ),
                  ],
                ),
              )
            else ...[
              _grpLabel(l10n.grpImage),
              _SliderRow(
                label: l10n.brightness,
                value: _brightness,
                onChanged: (v) => setState(() => _brightness = v),
              ),
              _SliderRow(
                label: l10n.contrast,
                value: _contrast,
                onChanged: (v) => setState(() => _contrast = v),
              ),
              _SliderRow(
                label: l10n.saturation,
                value: _saturation,
                onChanged: (v) => setState(() => _saturation = v),
              ),
              _SliderRow(
                label: l10n.sharpness,
                value: _sharpness,
                onChanged: (v) => setState(() => _sharpness = v),
              ),
              const SizedBox(height: 8),
              _SwitchRow(
                label: l10n.wdr,
                value: _wdr,
                onChanged: (v) => setState(() => _wdr = v),
              ),
              _ChoiceRow(
                label: l10n.nightVision,
                value: _night,
                options: {
                  'auto': l10n.nightAuto,
                  'open': l10n.nightOn,
                  'close': l10n.nightOff,
                },
                onChanged: (v) => setState(() => _night = v),
              ),
              const SizedBox(height: 16),
              _grpLabel(l10n.grpVideo),
              _StepRow(
                label: l10n.bitrate,
                suffix: 'kbps',
                value: _bitrate,
                min: 256,
                max: 4096,
                step: 256,
                onChanged: (v) => setState(() => _bitrate = v),
              ),
              _StepRow(
                label: l10n.fps,
                suffix: 'fps',
                value: _fps,
                min: 5,
                max: 30,
                step: 1,
                onChanged: (v) => setState(() => _fps = v),
              ),
              _StepRow(
                label: l10n.keyframeInterval,
                suffix: 'frames',
                value: _gop,
                min: 10,
                max: 200,
                step: 5,
                onChanged: (v) => setState(() => _gop = v),
              ),
              const SizedBox(height: 22),
              SizedBox(
                width: double.infinity,
                child: ElevatedButton(
                  onPressed: _saving ? null : _save,
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppColorsOscuros.accent,
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                  child: _saving
                      ? SizedBox(
                          width: 20,
                          height: 20,
                          child: VsCargando(
                            color: AppColorsOscuros.onAccent,
                          ),
                        )
                      : Text(
                          l10n.applyToCamera,
                          style: GoogleFonts.inter(
                            color: AppColorsOscuros.onAccent,
                            fontWeight: FontWeight.w700,
                            fontSize: 14,
                          ),
                        ),
                ),
              ),
            ],
            const SizedBox(height: 30),
          ],
        ),
      ),
    );
  }

  Widget _grpLabel(String t) => Padding(
    padding: const EdgeInsets.only(bottom: 6, top: 4),
    child: Text(
      t,
      style: GoogleFonts.inter(
        color: AppColorsOscuros.accent,
        fontSize: 11,
        fontWeight: FontWeight.w700,
        letterSpacing: 0.8,
      ),
    ),
  );
}

class _SliderRow extends StatelessWidget {
  final String label;
  final double value;
  final ValueChanged<double> onChanged;
  const _SliderRow({
    required this.label,
    required this.value,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        SizedBox(
          width: 86,
          child: Text(
            label,
            style: GoogleFonts.inter(
              color: AppColorsOscuros.textPrimary,
              fontSize: 13,
            ),
          ),
        ),
        Expanded(
          child: SliderTheme(
            data: SliderTheme.of(context).copyWith(
              activeTrackColor: AppColorsOscuros.accent,
              thumbColor: AppColorsOscuros.accent,
              inactiveTrackColor: AppColorsOscuros.border,
              overlayColor: AppColorsOscuros.accent.withAlpha(40),
              trackHeight: 3,
            ),
            child: Slider(
              value: value.clamp(0, 100),
              min: 0,
              max: 100,
              onChanged: onChanged,
            ),
          ),
        ),
        SizedBox(
          width: 32,
          child: Text(
            value.round().toString(),
            textAlign: TextAlign.end,
            style: GoogleFonts.robotoMono(
              color: AppColorsOscuros.textSecondary,
              fontSize: 12,
            ),
          ),
        ),
      ],
    );
  }
}

class _SwitchRow extends StatelessWidget {
  final String label;
  final bool value;
  final ValueChanged<bool> onChanged;
  const _SwitchRow({
    required this.label,
    required this.value,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          Expanded(
            child: Text(
              label,
              style: GoogleFonts.inter(
                color: AppColorsOscuros.textPrimary,
                fontSize: 13,
              ),
            ),
          ),
          Switch(
            value: value,
            onChanged: onChanged,
            activeColor: AppColorsOscuros.accent,
          ),
        ],
      ),
    );
  }
}

class _ChoiceRow extends StatelessWidget {
  final String label;
  final String value;
  final Map<String, String> options;
  final ValueChanged<String> onChanged;
  const _ChoiceRow({
    required this.label,
    required this.value,
    required this.options,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          Expanded(
            child: Text(
              label,
              style: GoogleFonts.inter(
                color: AppColorsOscuros.textPrimary,
                fontSize: 13,
              ),
            ),
          ),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            decoration: BoxDecoration(
              color: AppColorsOscuros.surfaceElevated,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: AppColorsOscuros.border),
            ),
            child: DropdownButtonHideUnderline(
              child: DropdownButton<String>(
                value: options.containsKey(value) ? value : options.keys.first,
                dropdownColor: AppColorsOscuros.surfaceElevated,
                style: GoogleFonts.inter(
                  color: AppColorsOscuros.textPrimary,
                  fontSize: 13,
                ),
                items: options.entries
                    .map(
                      (e) =>
                          DropdownMenuItem(value: e.key, child: Text(e.value)),
                    )
                    .toList(),
                onChanged: (v) {
                  if (v != null) onChanged(v);
                },
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _StepRow extends StatelessWidget {
  final String label, suffix;
  final int value, min, max, step;
  final ValueChanged<int> onChanged;
  const _StepRow({
    required this.label,
    required this.suffix,
    required this.value,
    required this.min,
    required this.max,
    required this.step,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          Expanded(
            child: Text(
              label,
              style: GoogleFonts.inter(
                color: AppColorsOscuros.textPrimary,
                fontSize: 13,
              ),
            ),
          ),
          _stepBtn(
            Icons.remove,
            () => onChanged((value - step).clamp(min, max)),
          ),
          Container(
            width: 78,
            alignment: Alignment.center,
            child: Text(
              '$value $suffix',
              style: GoogleFonts.robotoMono(
                color: AppColorsOscuros.textSecondary,
                fontSize: 12,
              ),
            ),
          ),
          _stepBtn(Icons.add, () => onChanged((value + step).clamp(min, max))),
        ],
      ),
    );
  }

  Widget _stepBtn(IconData icon, VoidCallback onTap) => GestureDetector(
    onTap: onTap,
    child: Container(
      width: 30,
      height: 30,
      decoration: BoxDecoration(
        color: AppColorsOscuros.surfaceElevated,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: AppColorsOscuros.border),
      ),
      child: Icon(icon, color: AppColorsOscuros.accent, size: 16),
    ),
  );
}

// ── Alert banner ─────────────────────────────────────────────────────────────

class _AlertBanner extends StatefulWidget {
  final SecurityEventModel event;
  final VoidCallback onDismiss;

  const _AlertBanner({required this.event, required this.onDismiss});

  @override
  State<_AlertBanner> createState() => _AlertBannerState();
}

class _AlertBannerState extends State<_AlertBanner>
    with TickerProviderStateMixin {
  late AnimationController _slideCtrl;
  late Animation<Offset> _slideAnim;
  late AnimationController _pulseCtrl;
  late Animation<double> _pulseAnim;
  late AnimationController _progressCtrl;

  static const _autoDismissDuration = Duration(seconds: 5);

  @override
  void initState() {
    super.initState();
    _slideCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 450),
    );
    _slideAnim = Tween<Offset>(
      begin: const Offset(0, -1.5),
      end: Offset.zero,
    ).animate(CurvedAnimation(parent: _slideCtrl, curve: Curves.easeOutBack));
    _pulseCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 800),
    )..repeat(reverse: true);
    _pulseAnim = Tween<double>(begin: 0.6, end: 1.0).animate(_pulseCtrl);
    _progressCtrl = AnimationController(
      vsync: this,
      duration: _autoDismissDuration,
    )..forward().whenComplete(_dismiss);
    _slideCtrl.forward();
  }

  @override
  void dispose() {
    _slideCtrl.dispose();
    _pulseCtrl.dispose();
    _progressCtrl.dispose();
    super.dispose();
  }

  void _dismiss() {
    if (!mounted) return;
    _slideCtrl.reverse().whenComplete(widget.onDismiss);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final color = _colorFor(widget.event.riskLevel);
    final label = l10n.eventTypeLabel(widget.event.eventType);
    final icon = _iconFor(widget.event.eventType);
    final pct = widget.event.confidenceScore;
    final time = DateFormat(
      'HH:mm:ss',
    ).format(widget.event.createdAt.toLocal());
    // La cámara va primero: con varias en la vivienda, saber QUÉ cámara avisa
    // es lo primero que se necesita para reaccionar.
    final camara = widget.event.cameraName;
    final sub = [
      if (camara != null && camara.isNotEmpty) camara,
      l10n.riskLabel(widget.event.riskLevel),
      if (pct != null) '${(pct * 100).toStringAsFixed(0)}%',
      time,
    ].join(' · ');

    // Compact slim banner pinned to the top — no longer covers half the screen.
    return Positioned(
      top: MediaQuery.of(context).padding.top + 8,
      left: 12,
      right: 12,
      child: SlideTransition(
        position: _slideAnim,
        child: GestureDetector(
          onTap: _dismiss,
          child: Container(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(12),
              color: const Color(0xF21A0A0A),
              border: Border.all(color: color.withAlpha(200), width: 1),
              boxShadow: [
                BoxShadow(
                  color: color.withAlpha(70),
                  blurRadius: 12,
                  spreadRadius: 1,
                ),
              ],
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(10, 8, 8, 8),
                    child: Row(
                      children: [
                        AnimatedBuilder(
                          animation: _pulseAnim,
                          builder: (_, __) => Opacity(
                            opacity: _pulseAnim.value,
                            child: Icon(icon, color: color, size: 18),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                label,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: GoogleFonts.inter(
                                  color: Colors.white,
                                  fontSize: 13,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              Text(
                                sub,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: GoogleFonts.inter(
                                  color: color,
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 6),
                        const Icon(
                          Icons.close,
                          color: Colors.white54,
                          size: 16,
                        ),
                      ],
                    ),
                  ),
                  AnimatedBuilder(
                    animation: _progressCtrl,
                    builder: (_, __) => LinearProgressIndicator(
                      value: 1.0 - _progressCtrl.value,
                      backgroundColor: Colors.white10,
                      valueColor: AlwaysStoppedAnimation<Color>(
                        color.withAlpha(160),
                      ),
                      minHeight: 2,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  static Color _colorFor(String risk) => switch (risk) {
    'Critical' || 'High' => AppColorsOscuros.alertRed,
    'Medium' => AppColorsOscuros.warningAmber,
    _ => AppColorsOscuros.safeGreen,
  };

  static IconData _iconFor(String type) => switch (type) {
    'FaceRecognized' => Icons.face_outlined,
    'UnknownFace' => Icons.person_off_outlined,
    'LowConfidenceFace' => Icons.help_outline,
    'ForcedAccessAttempt' || 'LockpickingAttempt' => Icons.lock_open_outlined,
    'Tailgating' || 'Climbing' => Icons.directions_walk,
    'Burglary' => Icons.home_work_outlined,
    'PhysicalAggression' || 'Assault' || 'Abuse' => Icons.sports_mma,
    'Stealing' || 'Shoplifting' || 'Robbery' => Icons.shopping_bag_outlined,
    'Vandalism' => Icons.broken_image_outlined,
    'Arson' => Icons.local_fire_department_outlined,
    'Explosion' => Icons.bolt_outlined,
    'Roadaccidents' => Icons.car_crash_outlined,
    'WeaponDetected' => Icons.gpp_bad_outlined,
    _ => Icons.warning_amber_outlined,
  };
}

// ── Grid layout ──────────────────────────────────────────────────────────────

class _GridLayout extends StatelessWidget {
  final List<CameraConfigModel> cameras;
  final Map<String, VideoController> controllers;
  final void Function(int) onTap;

  const _GridLayout({
    required this.cameras,
    required this.controllers,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final count = cameras.length;
    if (count == 0) {
      return Center(
        child: Text(
          context.l10n.noCameras,
          style: const TextStyle(color: Colors.white54),
        ),
      );
    }
    if (count == 1) {
      return _GridCell(
        camera: cameras[0],
        controller: controllers[cameras[0].id],
        onTap: () => onTap(0),
        showLabel: false,
      );
    }
    return GridView.builder(
      padding: const EdgeInsets.all(2),
      physics: const NeverScrollableScrollPhysics(),
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: count <= 2 ? 1 : 2,
        mainAxisSpacing: 2,
        crossAxisSpacing: 2,
        childAspectRatio: count <= 2
            ? (MediaQuery.of(context).size.width /
                  (MediaQuery.of(context).size.height / 2 - 60))
            : 16 / 9,
      ),
      itemCount: count,
      itemBuilder: (_, i) => _GridCell(
        camera: cameras[i],
        controller: controllers[cameras[i].id],
        onTap: () => onTap(i),
        showLabel: true,
      ),
    );
  }
}

class _GridCell extends StatelessWidget {
  final CameraConfigModel camera;
  final VideoController? controller;
  final VoidCallback onTap;
  final bool showLabel;

  const _GridCell({
    required this.camera,
    required this.controller,
    required this.onTap,
    required this.showLabel,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: ClipRect(
        child: Stack(
          fit: StackFit.expand,
          children: [
            Container(color: const Color(0xFF0A0F1E)),
            if (controller != null)
              Video(
                controller: controller!,
                controls: NoVideoControls,
                fit: BoxFit.cover,
                fill: Colors.black,
              )
            else
              Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox(
                      width: 22,
                      height: 22,
                      child: VsCargando(
                        color: AppColorsOscuros.accent,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      context.l10n.connecting,
                      style: GoogleFonts.inter(
                        color: Colors.white38,
                        fontSize: 11,
                      ),
                    ),
                  ],
                ),
              ),
            if (showLabel)
              Positioned(
                bottom: 0,
                left: 0,
                right: 0,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.bottomCenter,
                      end: Alignment.topCenter,
                      colors: [Colors.black.withAlpha(180), Colors.transparent],
                    ),
                  ),
                  child: Row(
                    children: [
                      const Icon(
                        Icons.videocam_outlined,
                        color: Colors.white70,
                        size: 13,
                      ),
                      const SizedBox(width: 5),
                      Expanded(
                        child: Text(
                          camera.name,
                          overflow: TextOverflow.ellipsis,
                          style: GoogleFonts.inter(
                            color: Colors.white70,
                            fontSize: 12,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                      const Icon(
                        Icons.fullscreen,
                        color: Colors.white38,
                        size: 16,
                      ),
                    ],
                  ),
                ),
              ),
            Positioned.fill(
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  onTap: onTap,
                  splashColor: AppColorsOscuros.accent.withAlpha(40),
                  highlightColor: Colors.transparent,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ── Small reusable widgets ────────────────────────────────────────────────────

class _IconBtn extends StatelessWidget {
  final IconData icon;
  final String? tooltip;
  final VoidCallback onTap;

  const _IconBtn({required this.icon, this.tooltip, required this.onTap});

  @override
  Widget build(BuildContext context) => GestureDetector(
    onTap: onTap,
    child: Tooltip(
      message: tooltip ?? '',
      child: Container(
        width: 36,
        height: 36,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: Colors.white.withAlpha(46),
          border: Border.all(color: Colors.white24),
        ),
        child: Icon(icon, color: Colors.white, size: 18),
      ),
    ),
  );
}

class _ProtocolTag extends StatelessWidget {
  final String protocol; // 'RTSP' | 'HLS' | '—'
  final bool fellBack;
  final VoidCallback onTap;

  const _ProtocolTag({
    required this.protocol,
    required this.fellBack,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final isRtsp = protocol == 'RTSP';
    final color = isRtsp
        ? AppColorsOscuros.safeGreen
        : (protocol == 'HLS' ? AppColorsOscuros.warningAmber : AppColorsOscuros.textMuted);
    // El respaldo ya se distingue por el color ambar; el simbolo de aviso
    // rompia la tipografia de la insignia.
    final label = fellBack && !isRtsp ? 'HLS' : protocol;
    return GestureDetector(
      onTap: onTap,
      child: Tooltip(
        message: isRtsp
            ? 'Modo RTSP (tiempo real). Toca para reconectar.'
            : 'Modo HLS (con retraso). Toca para forzar RTSP.',
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
          decoration: BoxDecoration(
            color: color.withAlpha(40),
            borderRadius: BorderRadius.circular(6),
            border: Border.all(color: color.withAlpha(140)),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 5,
                height: 5,
                decoration: BoxDecoration(color: color, shape: BoxShape.circle),
              ),
              const SizedBox(width: 5),
              Text(
                label,
                style: GoogleFonts.robotoMono(
                  color: color,
                  fontSize: 10,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ── AI live status banner ─────────────────────────────────────────────────────
// Shows the activity model's current prediction + a flashing SUSPICIOUS pill and
// chips for detected persons / objects / faces / behavior alerts. Driven by the
// Python /status/{camId} endpoint.

class _AiStatusBanner extends StatefulWidget {
  final Map<String, dynamic> status;
  const _AiStatusBanner({required this.status});

  @override
  State<_AiStatusBanner> createState() => _AiStatusBannerState();
}

class _AiStatusBannerState extends State<_AiStatusBanner>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 700),
  )..repeat(reverse: true);

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.status;
    final activity =
        (s['activity'] as Map?)?.cast<String, dynamic>() ?? const {};
    final label = (activity['label'] ?? '—').toString();
    final conf = (activity['confidence'] is num)
        ? (activity['confidence'] as num).toDouble()
        : 0.0;
    final intentState = ((s['intent'] as Map?)?['state'] ?? '').toString();
    final suspicious =
        s['suspicious'] == true ||
        intentState == 'suspect' ||
        intentState == 'high_risk';
    final persons = (s['persons'] is num) ? (s['persons'] as num).toInt() : 0;
    final objects =
        (s['objects'] as List?)?.map((e) => e.toString()).toList() ?? const [];
    final faces = (s['faces'] as List?) ?? const [];
    final alerts =
        (s['alerts'] as List?)?.map((e) => e.toString()).toList() ?? const [];

    final color = suspicious ? AppColorsOscuros.alertRed : AppColorsOscuros.safeGreen;

    final chips = <Widget>[
      if (persons > 0)
        _chip(Icons.person_outline, '$persons', AppColorsOscuros.accent),
      for (final o in objects)
        _chip(
          Icons.category_outlined,
          o,
          _isWeapon(o) ? AppColorsOscuros.alertRed : AppColorsOscuros.warningAmber,
        ),
      for (final f in faces)
        _chip(
          (f is Map && f['known'] == true)
              ? Icons.verified_user_outlined
              : Icons.help_outline,
          (f is Map ? (f['name'] ?? '?') : '?').toString(),
          (f is Map && f['known'] == true)
              ? AppColorsOscuros.safeGreen
              : AppColorsOscuros.alertRed,
        ),
    ];

    return AnimatedBuilder(
      animation: _pulse,
      builder: (_, __) {
        final glow = suspicious ? (0.4 + _pulse.value * 0.6) : 0.0;
        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            color: Colors.black.withAlpha(180),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: color.withAlpha(suspicious ? 230 : 140),
              width: 1.5,
            ),
            boxShadow: suspicious
                ? [
                    BoxShadow(
                      color: color.withAlpha((120 * glow).round()),
                      blurRadius: 16,
                      spreadRadius: 2,
                    ),
                  ]
                : null,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    suspicious
                        ? Icons.warning_amber_rounded
                        : Icons.psychology_outlined,
                    color: color,
                    size: 16,
                  ),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      (label == '—' || label.isEmpty)
                          ? (suspicious ? 'ACTIVIDAD SOSPECHOSA' : 'Vigilando')
                          : '$label · ${(conf * 100).toStringAsFixed(0)}%',
                      overflow: TextOverflow.ellipsis,
                      style: GoogleFonts.robotoMono(
                        color: Colors.white,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  if (suspicious)
                    Opacity(
                      opacity: 0.6 + _pulse.value * 0.4,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: AppColorsOscuros.alertRed,
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          'SOSPECHOSO',
                          style: GoogleFonts.inter(
                            color: Colors.white,
                            fontSize: 9,
                            fontWeight: FontWeight.w800,
                            letterSpacing: 1,
                          ),
                        ),
                      ),
                    )
                  else
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: AppColorsOscuros.safeGreen.withAlpha(40),
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(
                          color: AppColorsOscuros.safeGreen.withAlpha(120),
                        ),
                      ),
                      child: Text(
                        'NORMAL',
                        style: GoogleFonts.inter(
                          color: AppColorsOscuros.safeGreen,
                          fontSize: 9,
                          fontWeight: FontWeight.w800,
                          letterSpacing: 1,
                        ),
                      ),
                    ),
                ],
              ),
              // Chips en UNA sola fila horizontal (scroll), para no crecer en vertical
              // y tapar el video. Las alertas se resumen en un chip al final.
              if (chips.isNotEmpty || alerts.isNotEmpty) ...[
                const SizedBox(height: 6),
                SizedBox(
                  height: 24,
                  child: ListView(
                    scrollDirection: Axis.horizontal,
                    children: [
                      for (final c in chips)
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: c,
                        ),
                      if (alerts.isNotEmpty)
                        _chip(
                          Icons.priority_high_rounded,
                          alerts.length == 1
                              ? alerts.first
                              : '${alerts.length} alertas',
                          AppColorsOscuros.warningAmber,
                        ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );
  }

  static bool _isWeapon(String name) =>
      const {'knife', 'scissors', 'baseball bat'}.contains(name.toLowerCase());

  Widget _chip(IconData icon, String label, Color color) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
    decoration: BoxDecoration(
      color: color.withAlpha(30),
      borderRadius: BorderRadius.circular(20),
      border: Border.all(color: color.withAlpha(120)),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, color: color, size: 12),
        const SizedBox(width: 4),
        Text(
          label,
          style: GoogleFonts.inter(
            color: color,
            fontSize: 11,
            fontWeight: FontWeight.w600,
          ),
        ),
      ],
    ),
  );
}

class _ActionChip extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback onTap;

  const _ActionChip({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) => GestureDetector(
    onTap: onTap,
    child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      decoration: BoxDecoration(
        color: AppColorsOscuros.surface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppColorsOscuros.border),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, color: AppColorsOscuros.accent, size: 16),
          const SizedBox(width: 6),
          Text(
            label,
            style: GoogleFonts.inter(
              color: AppColorsOscuros.textPrimary,
              fontSize: 13,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      ),
    ),
  );
}

class _LiveBadge extends StatefulWidget {
  final bool isLive;
  const _LiveBadge({required this.isLive});

  @override
  State<_LiveBadge> createState() => _LiveBadgeState();
}

class _LiveBadgeState extends State<_LiveBadge>
    with SingleTickerProviderStateMixin {
  late AnimationController _pulse;

  @override
  void initState() {
    super.initState();
    _pulse = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 900),
    )..repeat(reverse: true);
  }

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
    decoration: BoxDecoration(
      color: (widget.isLive ? AppColorsOscuros.alertRed : AppColorsOscuros.textMuted)
          .withAlpha(230),
      borderRadius: BorderRadius.circular(6),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        AnimatedBuilder(
          animation: _pulse,
          builder: (_, __) => Opacity(
            opacity: widget.isLive ? 0.5 + _pulse.value * 0.5 : 1.0,
            child: Container(
              width: 6,
              height: 6,
              decoration: const BoxDecoration(
                color: Colors.white,
                shape: BoxShape.circle,
              ),
            ),
          ),
        ),
        const SizedBox(width: 6),
        Text(
          widget.isLive ? context.l10n.live : 'OFFLINE',
          style: GoogleFonts.inter(
            color: Colors.white,
            fontSize: 10,
            fontWeight: FontWeight.w700,
            letterSpacing: 1.5,
          ),
        ),
      ],
    ),
  );
}
