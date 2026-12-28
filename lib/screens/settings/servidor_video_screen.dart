import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:provider/provider.dart';

import '../../core/i18n/app_localizations.dart';
import '../../core/network/api_client.dart';
import '../../core/theme/app_theme.dart';
import '../../providers/camera_provider.dart';
import '../../widgets/vs_cargando.dart';

/// Solo para administradores: elige por qué servidor pasa el video de cada
/// cuenta (hogar).
///
/// - **Oracle**: la VM del backend retransmite el video en vivo, sin IA. Es
///   barata pero chica, así que el backend limita cuántos hogares caben.
/// - **Azure**: la VM de IA (video + detección). Es lo de siempre.
///
/// Usa `GET/PUT /api/admin/retransmision`, lo mismo que la sección
/// «Servidor de video» del panel web.
class ServidorVideoScreen extends StatefulWidget {
  const ServidorVideoScreen({super.key});

  @override
  State<ServidorVideoScreen> createState() => _ServidorVideoScreenState();
}

class _ServidorVideoScreenState extends State<ServidorVideoScreen> {
  Map<String, dynamic>? _resumen;
  String? _error;
  bool _cargando = true;
  final Set<String> _cambiando = {};
  final _buscar = TextEditingController();
  bool _soloOracle = false;

  bool get _en => context.l10n.localeCode == 'en';
  String _t(String es, String en) => _en ? en : es;

  @override
  void initState() {
    super.initState();
    _cargar();
  }

  @override
  void dispose() {
    _buscar.dispose();
    super.dispose();
  }

  Future<void> _cargar() async {
    setState(() { _cargando = true; _error = null; });
    try {
      final r = await context.read<ApiClient>().get<Map<String, dynamic>>('/api/admin/retransmision');
      if (mounted) setState(() { _resumen = r; _cargando = false; });
    } on ApiException catch (e) {
      if (mounted) setState(() { _error = e.message; _cargando = false; });
    } catch (_) {
      if (mounted) setState(() { _error = _t('No se pudo cargar', 'Could not load'); _cargando = false; });
    }
  }

  Future<void> _cambiar(Map<String, dynamic> hogar, String servidor) async {
    final id = hogar['hogarId'] as String;
    setState(() => _cambiando.add(id));
    try {
      final r = await context
          .read<ApiClient>()
          .put<Map<String, dynamic>>('/api/admin/retransmision/$id', body: {'servidor': servidor});
      if (!mounted) return;
      setState(() => _resumen = r);
      // Si es mi propio hogar, la pestaña Cámara toma las URL nuevas ya.
      context.read<CameraProvider>().fetchCameras();
      _aviso(servidor == 'oracle'
          ? _t('Ahora va por Oracle (solo video en vivo).', 'Now on Oracle (live video only).')
          : _t('Ahora va por Azure (video + IA).', 'Now on Azure (video + AI).'));
    } on ApiException catch (e) {
      _aviso(e.message);
    } catch (_) {
      _aviso(_t('No se pudo cambiar', 'Could not change it'));
    } finally {
      if (mounted) setState(() => _cambiando.remove(id));
    }
  }

  void _aviso(String texto) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(texto)));
  }

  List<Map<String, dynamic>> get _hogares {
    final todos = ((_resumen?['hogares'] as List?) ?? const []).cast<Map<String, dynamic>>();
    final q = _buscar.text.trim().toLowerCase();
    return todos.where((h) {
      if (_soloOracle && h['servidor'] != 'oracle') return false;
      if (q.isEmpty) return true;
      return '${h['dueno'] ?? ''} ${h['correo'] ?? ''}'.toLowerCase().contains(q);
    }).toList()
      // Los de Oracle primero; luego por nombre.
      ..sort((a, b) {
        final o = (b['servidor'] == 'oracle' ? 1 : 0) - (a['servidor'] == 'oracle' ? 1 : 0);
        if (o != 0) return o;
        return '${a['dueno'] ?? a['correo'] ?? ''}'.toLowerCase()
            .compareTo('${b['dueno'] ?? b['correo'] ?? ''}'.toLowerCase());
      });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        title: Text(_t('Servidor de video', 'Video server')),
        actions: [
          IconButton(
            tooltip: _t('Actualizar', 'Refresh'),
            icon: const Icon(Icons.refresh),
            onPressed: _cargando ? null : _cargar,
          ),
        ],
      ),
      body: _cuerpo(),
    );
  }

  Widget _cuerpo() {
    if (_cargando && _resumen == null) {
      return Center(child: VsCargando(color: AppColors.accent));
    }
    if (_error != null && _resumen == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Icon(Icons.cloud_off_rounded, color: AppColors.warningAmber, size: 44),
            const SizedBox(height: 12),
            Text(_error!, textAlign: TextAlign.center,
                style: GoogleFonts.inter(fontSize: 14, color: AppColors.textSecondary)),
            const SizedBox(height: 12),
            TextButton(onPressed: _cargar, child: Text(_t('Reintentar', 'Retry'))),
          ]),
        ),
      );
    }
    final r = _resumen!;
    final habilitado = r['habilitado'] == true;
    final enOracle = (r['hogaresOracle'] as num?)?.toInt() ?? 0;
    final max = (r['maxHogares'] as num?)?.toInt() ?? 0;
    final responde = r['servidorVideoResponde'] == true;
    final transmisiones = ((r['transmisiones'] as List?) ?? const []).cast<Map<String, dynamic>>();
    final lectores = transmisiones.fold<int>(0, (s, t) => s + ((t['lectores'] as num?)?.toInt() ?? 0));
    final hogares = _hogares;

    return RefreshIndicator(
      onRefresh: _cargar,
      child: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          Text(
            _t('Oracle retransmite el video en vivo sin IA: sirve para ver las cámaras con poco gasto. '
                    'Azure es la VM de IA (video + detección). Elige por cuenta; los miembros del hogar '
                    'siguen a su dueño.',
                'Oracle relays live video without AI: a low-cost way to watch the cameras. '
                    'Azure is the AI VM (video + detection). Choose per account; household members '
                    'follow the owner.'),
            style: GoogleFonts.inter(fontSize: 12, color: AppColors.textSecondary, height: 1.4),
          ),
          const SizedBox(height: 16),
          Row(children: [
            Expanded(child: _Kpi(
              titulo: _t('Hogares en Oracle', 'Households on Oracle'),
              valor: '$enOracle / $max',
              color: enOracle >= max ? AppColors.warningAmber : AppColors.accent,
            )),
            const SizedBox(width: 10),
            Expanded(child: _Kpi(
              titulo: _t('Transmitiendo', 'Streaming'),
              valor: '${transmisiones.where((t) => t['listo'] == true).length}',
              detalle: _t('$lectores viendo', '$lectores watching'),
              color: AppColors.safeGreen,
            )),
          ]),
          const SizedBox(height: 10),
          if (!habilitado)
            _Banda(color: AppColors.warningAmber,
                texto: _t('La retransmisión por Oracle está apagada en el backend (RelayOracle:Habilitado).',
                    'Oracle relay is turned off in the backend (RelayOracle:Habilitado).'))
          else if (!responde)
            _Banda(color: AppColors.alertRed,
                texto: _t('El servidor de video de Oracle no responde.', 'The Oracle video server is not responding.')),
          const SizedBox(height: 16),
          TextField(
            controller: _buscar,
            onChanged: (_) => setState(() {}),
            style: GoogleFonts.inter(fontSize: 14, color: AppColors.textPrimary),
            decoration: InputDecoration(
              hintText: _t('Buscar por nombre o correo', 'Search by name or email'),
              prefixIcon: const Icon(Icons.search, size: 20),
              isDense: true,
              filled: true,
              fillColor: AppColors.surface,
              border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12), borderSide: BorderSide(color: AppColors.border)),
              enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12), borderSide: BorderSide(color: AppColors.border)),
            ),
          ),
          const SizedBox(height: 8),
          Row(children: [
            FilterChip(
              label: Text(_t('Solo Oracle', 'Oracle only')),
              selected: _soloOracle,
              onSelected: (v) => setState(() => _soloOracle = v),
            ),
            const Spacer(),
            Text(_t('${hogares.length} cuentas', '${hogares.length} accounts'),
                style: GoogleFonts.inter(fontSize: 12, color: AppColors.textMuted)),
          ]),
          const SizedBox(height: 8),
          ...hogares.map((h) => _TarjetaHogar(
                hogar: h,
                en: _en,
                ocupado: _cambiando.contains(h['hogarId']),
                lleno: enOracle >= max,
                habilitado: habilitado,
                onCambiar: (s) => _cambiar(h, s),
              )),
          if (hogares.isEmpty)
            Padding(
              padding: const EdgeInsets.all(24),
              child: Text(_t('No hay cuentas con ese filtro.', 'No accounts match.'),
                  textAlign: TextAlign.center,
                  style: GoogleFonts.inter(fontSize: 13, color: AppColors.textMuted)),
            ),
          const SizedBox(height: 24),
        ],
      ),
    );
  }
}

class _Kpi extends StatelessWidget {
  final String titulo;
  final String valor;
  final String? detalle;
  final Color color;
  const _Kpi({required this.titulo, required this.valor, required this.color, this.detalle});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(titulo, style: GoogleFonts.inter(fontSize: 11, color: AppColors.textSecondary)),
        const SizedBox(height: 4),
        Text(valor, style: GoogleFonts.inter(fontSize: 22, fontWeight: FontWeight.w700, color: color)),
        if (detalle != null)
          Text(detalle!, style: GoogleFonts.inter(fontSize: 11, color: AppColors.textMuted)),
      ]),
    );
  }
}

class _Banda extends StatelessWidget {
  final Color color;
  final String texto;
  const _Banda({required this.color, required this.texto});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      child: Text(texto, style: GoogleFonts.inter(fontSize: 12, color: color, height: 1.4)),
    );
  }
}

class _TarjetaHogar extends StatelessWidget {
  final Map<String, dynamic> hogar;
  final bool en;
  final bool ocupado;
  final bool lleno;
  final bool habilitado;
  final ValueChanged<String> onCambiar;
  const _TarjetaHogar({
    required this.hogar,
    required this.en,
    required this.ocupado,
    required this.lleno,
    required this.habilitado,
    required this.onCambiar,
  });

  String _t(String es, String en_) => en ? en_ : es;

  @override
  Widget build(BuildContext context) {
    final oracle = hogar['servidor'] == 'oracle';
    final camaras = ((hogar['camaras'] as List?) ?? const []).cast<Map<String, dynamic>>();
    final miembros = (hogar['miembros'] as num?)?.toInt() ?? 0;
    final nombre = (hogar['dueno'] as String?)?.trim();
    final correo = hogar['correo'] as String?;
    final puedePasar = habilitado && !lleno;

    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: oracle ? AppColors.accent.withValues(alpha: 0.6) : AppColors.border),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(nombre?.isNotEmpty == true ? nombre! : (correo ?? '—'),
                  overflow: TextOverflow.ellipsis,
                  style: GoogleFonts.inter(fontSize: 14, fontWeight: FontWeight.w600, color: AppColors.textPrimary)),
              if (correo != null && nombre?.isNotEmpty == true)
                Text(correo, overflow: TextOverflow.ellipsis,
                    style: GoogleFonts.inter(fontSize: 12, color: AppColors.textSecondary)),
              Text(
                _t('$miembros miembro(s) · ${camaras.length} cámara(s)', '$miembros member(s) · ${camaras.length} camera(s)'),
                style: GoogleFonts.inter(fontSize: 11, color: AppColors.textMuted),
              ),
            ]),
          ),
          const SizedBox(width: 8),
          _Etiqueta(oracle: oracle, en: en),
        ]),
        if (camaras.isNotEmpty) ...[
          const SizedBox(height: 8),
          Wrap(spacing: 6, runSpacing: 6, children: camaras.map((c) {
            final vivo = c['enVivo'] == true;
            return Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              decoration: BoxDecoration(
                color: AppColors.background,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: AppColors.border),
              ),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(Icons.circle, size: 8, color: vivo ? AppColors.safeGreen : AppColors.textMuted),
                const SizedBox(width: 6),
                Text('${c['nombre']}${c['activa'] == false ? _t(' (apagada)', ' (off)') : ''}',
                    style: GoogleFonts.inter(fontSize: 11, color: AppColors.textSecondary)),
              ]),
            );
          }).toList()),
        ],
        const SizedBox(height: 10),
        SizedBox(
          width: double.infinity,
          child: ocupado
              ? Center(child: Padding(
                  padding: const EdgeInsets.all(6),
                  child: VsCargando(size: 22, color: AppColors.accent)))
              : OutlinedButton.icon(
                  onPressed: oracle
                      ? () => onCambiar('azure')
                      : (puedePasar ? () => onCambiar('oracle') : null),
                  icon: Icon(oracle ? Icons.psychology_outlined : Icons.cell_tower, size: 18),
                  label: Text(oracle
                      ? _t('Volver a Azure (video + IA)', 'Back to Azure (video + AI)')
                      : (lleno
                          ? _t('Oracle está lleno', 'Oracle is full')
                          : _t('Pasar a Oracle (solo video)', 'Move to Oracle (video only)'))),
                ),
        ),
      ]),
    );
  }
}

class _Etiqueta extends StatelessWidget {
  final bool oracle;
  final bool en;
  const _Etiqueta({required this.oracle, required this.en});

  @override
  Widget build(BuildContext context) {
    final color = oracle ? AppColors.accent : AppColors.textSecondary;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Text(oracle ? 'Oracle' : 'Azure',
          style: GoogleFonts.inter(fontSize: 12, fontWeight: FontWeight.w600, color: color)),
    );
  }
}
