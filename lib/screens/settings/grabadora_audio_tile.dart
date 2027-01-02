import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_fonts/google_fonts.dart';

import '../../core/theme/app_theme.dart';
import '../../data/services/grabadora_audio.dart';
import 'limite_grabacion_campo.dart';

/// Herramientas de desarrollador → botón de la grabadora de audio (pruebas).
/// No muestra la ruta ni lista las grabaciones: solo iniciar/detener y el tiempo.
class GrabadoraAudioTile extends StatefulWidget {
  const GrabadoraAudioTile({super.key});

  @override
  State<GrabadoraAudioTile> createState() => _GrabadoraAudioTileState();
}

class _GrabadoraAudioTileState extends State<GrabadoraAudioTile> {
  bool _grabando = false;
  bool _ocupado = false;
  DateTime? _desde;
  Timer? _reloj;
  /// Máximo de la grabación en curso (solo iPhone); null = sin límite.
  int? _maxSegundos;
  bool _conError = false;
  final _limiteCtrl = TextEditingController();
  bool get _conLimite => defaultTargetPlatform == TargetPlatform.iOS;

  @override
  void initState() {
    super.initState();
    _leerEstado();
  }

  @override
  void dispose() {
    _reloj?.cancel();
    _limiteCtrl.dispose();
    super.dispose();
  }

  Future<void> _leerEstado() async {
    try {
      final e = await GrabadoraAudio.estado();
      if (!mounted) return;
      final ms = (e['desdeMs'] as num?)?.toInt() ?? 0;
      _maxSegundos = (e['maxSegundos'] as num?)?.toInt();
      _poner(e['grabando'] == true, ms > 0 ? DateTime.fromMillisecondsSinceEpoch(ms) : null);
      final err = e['error'] as String?;
      _conError = err != null;
      if (err != null && !_grabando) _aviso(err);
    } catch (_) {/* plataforma sin la grabadora */}
  }

  void _poner(bool grabando, DateTime? desde) {
    setState(() {
      _grabando = grabando;
      _desde = grabando ? (desde ?? DateTime.now()) : null;
    });
    _reloj?.cancel();
    if (grabando) _reloj = Timer.periodic(const Duration(seconds: 1), (_) => _tic());
  }

  /// Con límite, el código nativo detiene la grabación solo: se pregunta el
  /// estado real para que el botón lo refleje.
  Future<void> _tic() async {
    setState(() {});
    if (_maxSegundos == null || _ocupado) return;
    await _leerEstado();
    if (mounted && !_grabando && !_ocupado && !_conError) _aviso('Tiempo máximo alcanzado. Grabación guardada');
  }

  Future<void> _alternar() async {
    if (_ocupado) return;
    int? max;
    if (_conLimite && !_grabando) {
      final texto = _limiteCtrl.text.trim();
      final minutos = int.tryParse(texto);
      if (texto.isNotEmpty && (minutos == null || minutos < 1)) {
        _aviso('El tiempo máximo debe ser de 1 minuto o más');
        return;
      }
      max = minutos == null ? null : minutos * 60;
      FocusScope.of(context).unfocus();
    }
    setState(() => _ocupado = true);
    try {
      if (_grabando) {
        await GrabadoraAudio.detener();
        _poner(false, null);
        _aviso('Grabación guardada');
      } else {
        await GrabadoraAudio.iniciar(maxSegundos: max);
        // El servicio arranca aparte: se confirma con su estado real.
        await Future<void>.delayed(const Duration(milliseconds: 600));
        await _leerEstado();
      }
    } on PlatformException catch (e) {
      _aviso(e.message ?? 'No se pudo grabar');
    } finally {
      if (mounted) setState(() => _ocupado = false);
    }
  }

  void _aviso(String t) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(t)));
  }

  String _tiempo() => _formato(_desde == null ? Duration.zero : DateTime.now().difference(_desde!));

  String _formato(Duration d) {
    String dos(int n) => n.toString().padLeft(2, '0');
    return '${dos(d.inHours)}:${dos(d.inMinutes % 60)}:${dos(d.inSeconds % 60)}';
  }

  @override
  Widget build(BuildContext context) {
    final color = _grabando ? AppColors.alertRed : AppColors.accent;
    final boton = GestureDetector(
      onTap: _alternar,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
        decoration: BoxDecoration(
          color: AppColors.surface,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: _grabando ? AppColors.alertRed : AppColors.border),
        ),
        child: Row(children: [
          Icon(_grabando ? Icons.stop_circle_outlined : Icons.mic_none, color: color, size: 18),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(_grabando ? 'Detener grabación de audio' : 'Grabar audio (prueba)',
                  style: GoogleFonts.inter(fontSize: 14, color: AppColors.textPrimary)),
              Text(_grabando ? 'Grabando · ${_tiempo()}${_maxSegundos == null ? '' : ' / ${_formato(Duration(seconds: _maxSegundos!))}'}' : 'Sigue grabando con la app minimizada',
                  style: GoogleFonts.robotoMono(fontSize: 11, color: color)),
            ]),
          ),
          if (_ocupado) SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: color)),
        ]),
      ),
    );
    if (!_conLimite) return boton;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      boton,
      if (!_grabando) ...[
        const SizedBox(height: 12),
        LimiteGrabacionCampo(controller: _limiteCtrl),
      ],
    ]);
  }
}
