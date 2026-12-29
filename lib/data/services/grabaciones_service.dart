import 'package:dio/dio.dart';

import '../../core/network/api_client.dart';
import '../models/camera_config_model.dart';

/// Un tramo continuo grabado (hora local del teléfono).
class TramoGrabacion {
  final DateTime inicio;
  final DateTime fin;
  const TramoGrabacion(this.inicio, this.fin);

  Duration get duracion => fin.difference(inicio);
  bool contiene(DateTime t) => !t.isBefore(inicio) && t.isBefore(fin);

  @override
  bool operator ==(Object other) => other is TramoGrabacion && other.inicio == inicio && other.fin == fin;
  @override
  int get hashCode => Object.hash(inicio, fin);
}

/// Lo grabado de una cámara (hasta 14 días, se borra solo lo más viejo).
class ListaGrabaciones {
  final String clave;
  final List<TramoGrabacion> tramos;
  const ListaGrabaciones(this.clave, this.tramos);

  DateTime? get primera => tramos.isEmpty ? null : tramos.first.inicio;
  DateTime? get ultima => tramos.isEmpty ? null : tramos.last.fin;

  factory ListaGrabaciones.fromJson(Map<String, dynamic> j) => ListaGrabaciones(
        j['clave'] as String? ?? '',
        ((j['tramos'] as List?) ?? const [])
            .cast<Map<String, dynamic>>()
            .map((t) => TramoGrabacion(
                  DateTime.parse(t['inicio'] as String).toLocal(),
                  DateTime.parse(t['fin'] as String).toLocal(),
                ))
            .toList()
          ..sort((a, b) => a.inicio.compareTo(b.inicio)),
      );

  /// Tramo que contiene [t], o null si [t] cae en un hueco.
  TramoGrabacion? tramoEn(DateTime t) {
    for (final x in tramos) {
      if (x.contiene(t)) return x;
    }
    return null;
  }

  /// Primer tramo que empieza después de [t] (para saltar huecos).
  TramoGrabacion? siguienteDesde(DateTime t) {
    for (final x in tramos) {
      if (x.inicio.isAfter(t)) return x;
    }
    return null;
  }

  /// Tramos recortados al día local de [dia] (para dibujar la línea de tiempo).
  List<TramoGrabacion> delDia(DateTime dia) {
    final a = DateTime(dia.year, dia.month, dia.day);
    final b = a.add(const Duration(days: 1));
    return [
      for (final t in tramos)
        if (t.fin.isAfter(a) && t.inicio.isBefore(b))
          TramoGrabacion(t.inicio.isBefore(a) ? a : t.inicio, t.fin.isAfter(b) ? b : t.fin),
    ];
  }

  /// Días locales (a medianoche) que tienen algo grabado, del más nuevo al más viejo.
  List<DateTime> get dias {
    final set = <DateTime>{};
    for (final t in tramos) {
      var d = DateTime(t.inicio.year, t.inicio.month, t.inicio.day);
      while (d.isBefore(t.fin)) {
        set.add(d);
        d = DateTime(d.year, d.month, d.day + 1);
      }
    }
    return set.toList()..sort((a, b) => b.compareTo(a));
  }

  /// Cuánto hay grabado entre [a] y [b].
  Duration grabadoEntre(DateTime a, DateTime b) {
    var total = Duration.zero;
    for (final t in tramos) {
      final i = t.inicio.isAfter(a) ? t.inicio : a;
      final f = t.fin.isBefore(b) ? t.fin : b;
      if (f.isAfter(i)) total += f.difference(i);
    }
    return total;
  }
}

/// Grabaciones 24/7 del servidor de video de Oracle. Todo va por el host de
/// video de la cámara (vigishield.app), no por api.vigishield.app: los videos no
/// deben pasar por Cloudflare.
class GrabacionesService {
  final ApiClient _api;
  GrabacionesService(this._api);

  /// Lo más largo que se puede guardar de una vez (igual que el backend).
  static const maxDescarga = Duration(hours: 2);

  static String? hostDe(CameraConfigModel c) {
    final u = Uri.tryParse(c.hlsViewUrl ?? '');
    return (u == null || u.host.isEmpty) ? null : u.host;
  }

  static String rfc3339(DateTime t) => t.toUtc().toIso8601String();

  Future<ListaGrabaciones> lista(CameraConfigModel c) async {
    final host = hostDe(c);
    if (host == null) throw ApiException('Cámara sin servidor de video', null);
    try {
      final r = await _api.dio.get<Map<String, dynamic>>('https://$host/grabaciones/api/${c.id}/lista');
      return ListaGrabaciones.fromJson(r.data!);
    } on DioException catch (e) {
      final d = e.response?.data;
      throw ApiException(d is Map && d['error'] is String ? d['error'] as String : 'No se pudo cargar', e.response?.statusCode);
    }
  }

  /// URL del video desde [inicio] durante [duracion] (fMP4 en streaming).
  static String urlVideo(String host, String clave, DateTime inicio, Duration duracion) =>
      Uri.https(host, '/grabaciones/video', {
        'path': clave,
        'start': rfc3339(inicio),
        'duration': (duracion.inMilliseconds / 1000).toStringAsFixed(3),
        'format': 'fmp4',
      }).toString();

  /// Descarga el fragmento [inicio, fin] como MP4 a [destino]. El servidor
  /// tarda en armarlo (unos segundos por cada media hora) antes del primer byte.
  Future<void> descargar(CameraConfigModel c, DateTime inicio, DateTime fin, String destino,
      {void Function(int recibido, int total)? progreso, CancelToken? cancelar}) async {
    final host = hostDe(c);
    if (host == null) throw ApiException('Cámara sin servidor de video', null);
    final url = Uri.https(host, '/grabaciones/api/${c.id}/descargar', {
      'inicio': rfc3339(inicio),
      'fin': rfc3339(fin),
    }).toString();
    try {
      await _api.dio.download(url, destino,
          onReceiveProgress: progreso,
          cancelToken: cancelar,
          options: Options(receiveTimeout: const Duration(minutes: 15)));
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel) rethrow;
      final code = e.response?.statusCode;
      throw ApiException(
          switch (code) {
            404 => 'No hay grabación en ese rango',
            409 => 'Ya se está preparando otra descarga. Intenta en un momento.',
            400 => 'Rango no válido (máximo 2 horas)',
            _ => 'No se pudo descargar el video',
          },
          code);
    }
  }
}
