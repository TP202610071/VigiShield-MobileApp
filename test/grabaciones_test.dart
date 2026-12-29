import 'package:flutter_test/flutter_test.dart';
import 'package:vigishield_mobile_app/data/services/grabaciones_service.dart';

void main() {
  DateTime t(int d, int h, [int m = 0]) => DateTime(2026, 12, d, h, m);
  final lista = ListaGrabaciones('abc', [
    TramoGrabacion(t(28, 22), t(29, 1)), // cruza la medianoche
    TramoGrabacion(t(29, 8), t(29, 9, 30)),
    TramoGrabacion(t(29, 10), t(29, 12)),
  ]);

  test('encuentra el tramo de una hora y salta los huecos', () {
    expect(lista.tramoEn(t(29, 8, 15)), lista.tramos[1]);
    expect(lista.tramoEn(t(29, 9, 45)), isNull); // hueco
    expect(lista.siguienteDesde(t(29, 9, 45)), lista.tramos[2]);
    expect(lista.siguienteDesde(t(29, 13)), isNull);
  });

  test('días con grabación, del más nuevo al más viejo', () {
    expect(lista.dias, [DateTime(2026, 12, 29), DateTime(2026, 12, 28)]);
  });

  test('los tramos se recortan al día para la línea de tiempo', () {
    final d29 = lista.delDia(DateTime(2026, 12, 29));
    expect(d29.first, TramoGrabacion(DateTime(2026, 12, 29), t(29, 1)));
    expect(d29.length, 3);
    expect(lista.delDia(DateTime(2026, 12, 28)), [TramoGrabacion(t(28, 22), DateTime(2026, 12, 29))]);
  });

  test('cuánto hay grabado en un rango (para el fragmento)', () {
    expect(lista.grabadoEntre(t(29, 9), t(29, 11)), const Duration(minutes: 90));
    expect(lista.grabadoEntre(t(29, 9, 40), t(29, 9, 50)), Duration.zero);
  });

  test('URL del video al host de la cámara, en UTC', () {
    final u = Uri.parse(GrabacionesService.urlVideo(
        'vigishield.app', 'abc', DateTime.utc(2026, 12, 29, 15), const Duration(minutes: 30)));
    expect(u.host, 'vigishield.app');
    expect(u.path, '/grabaciones/video');
    expect(u.queryParameters['path'], 'abc');
    expect(u.queryParameters['start'], '2026-12-29T15:00:00.000Z');
    expect(u.queryParameters['duration'], '1800.000');
  });

  test('lee la lista del backend en hora local y ordenada', () {
    final l = ListaGrabaciones.fromJson({
      'clave': 'abc',
      'tramos': [
        {'inicio': '2026-12-29T15:00:00Z', 'fin': '2026-12-29T16:00:00Z'},
        {'inicio': '2026-12-29T10:00:00Z', 'fin': '2026-12-29T11:00:00Z'},
      ],
    });
    expect(l.primera, DateTime.utc(2026, 12, 29, 10).toLocal());
    expect(l.ultima, DateTime.utc(2026, 12, 29, 16).toLocal());
  });
}
