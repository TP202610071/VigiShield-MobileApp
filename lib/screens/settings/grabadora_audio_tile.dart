import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_fonts/google_fonts.dart';

import '../../core/theme/app_theme.dart';
import '../../data/services/grabadora_audio.dart';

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

  @override
  void initState() {
    super.initState();
    _leerEstado();
  }

  @override
  void dispose() {
    _reloj?.cancel();
    super.dispose();
  }

  Future<void> _leerEstado() async {
    try {
      final e = await GrabadoraAudio.estado();
      if (!mounted) return;
      final ms = (e['desdeMs'] as num?)?.toInt() ?? 0;
      _poner(e['grabando'] == true, ms > 0 ? DateTime.fromMillisecondsSinceEpoch(ms) : null);
      final err = e['error'] as String?;
      if (err != null && !_grabando) _aviso(err);
    } catch (_) {/* plataforma sin la grabadora */}
  }

  void _poner(bool grabando, DateTime? desde) {
    setState(() {
      _grabando = grabando;
      _desde = grabando ? (desde ?? DateTime.now()) : null;
    });
    _reloj?.cancel();
    if (grabando) _reloj = Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
  }

  Future<void> _alternar() async {
    if (_ocupado) return;
    setState(() => _ocupado = true);
    try {
      if (_grabando) {
        await GrabadoraAudio.detener();
        _poner(false, null);
        _aviso('Grabación guardada');
      } else {
        await GrabadoraAudio.iniciar();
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

  String _tiempo() {
    final d = _desde == null ? Duration.zero : DateTime.now().difference(_desde!);
    String dos(int n) => n.toString().padLeft(2, '0');
    return '${dos(d.inHours)}:${dos(d.inMinutes % 60)}:${dos(d.inSeconds % 60)}';
  }

  @override
  Widget build(BuildContext context) {
    final color = _grabando ? AppColors.alertRed : AppColors.accent;
    return GestureDetector(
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
              Text(_grabando ? 'Grabando · ${_tiempo()}' : 'Sigue grabando con la app minimizada',
                  style: GoogleFonts.robotoMono(fontSize: 11, color: color)),
            ]),
          ),
          if (_ocupado) SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: color)),
        ]),
      ),
    );
  }
}
