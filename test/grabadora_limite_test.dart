import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:vigishield_mobile_app/screens/settings/grabadora_audio_tile.dart';

void main() {
  const canal = MethodChannel('vigishield/grabadora');
  late bool grabando;
  int? max;
  String? error;
  late List<MethodCall> inicios;

  setUp(() {
    GoogleFonts.config.allowRuntimeFetching = false;
    grabando = false;
    max = null;
    error = null;
    inicios = [];
    TestWidgetsFlutterBinding.ensureInitialized()
        .defaultBinaryMessenger
        .setMockMethodCallHandler(canal, (c) async {
      switch (c.method) {
        case 'iniciar':
          inicios.add(c);
          grabando = true;
          max = (c.arguments as Map?)?['maxSegundos'] as int?;
          return '/x.m4a';
        case 'detener':
          grabando = false;
          return '/x.m4a';
        default:
          return {'grabando': grabando, 'desdeMs': DateTime.now().millisecondsSinceEpoch, 'maxSegundos': max, 'error': error};
      }
    });
  });

  Future<void> abrir(WidgetTester t) async {
    await t.pumpWidget(const MaterialApp(home: Scaffold(body: GrabadoraAudioTile())));
    await t.pump();
  }

  Future<void> grabar(WidgetTester t) async {
    await t.tap(find.text('Grabar audio (prueba)'));
    await t.pump(const Duration(milliseconds: 700));
    await t.pump();
  }

  final ios = TargetPlatformVariant.only(TargetPlatform.iOS);

  testWidgets('sin tiempo máximo graba sin límite', (t) async {
    await abrir(t);
    await grabar(t);
    expect(inicios.single.arguments, isNull);
    expect(find.text('Detener grabación de audio'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  }, variant: ios);

  testWidgets('con máximo lo envía en segundos y refleja que se detuvo sola', (t) async {
    await abrir(t);
    await t.enterText(find.byType(TextField), '5');
    await grabar(t);
    expect(inicios.single.arguments, {'maxSegundos': 300});
    expect(find.textContaining('/ 00:05:00'), findsOneWidget);
    grabando = false; // lo detuvo el código nativo
    await t.pump(const Duration(seconds: 1));
    await t.pump();
    expect(find.text('Grabar audio (prueba)'), findsOneWidget);
    expect(find.textContaining('Tiempo máximo alcanzado'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  }, variant: ios);

  testWidgets('si se corta por un error muestra el error, no el máximo', (t) async {
    await abrir(t);
    await t.enterText(find.byType(TextField), '5');
    await grabar(t);
    grabando = false;
    error = 'Error al grabar';
    await t.pump(const Duration(seconds: 1));
    await t.pump();
    expect(find.text('Error al grabar'), findsOneWidget);
    expect(find.textContaining('Tiempo máximo alcanzado'), findsNothing);
    await t.pumpWidget(const SizedBox());
  }, variant: ios);

  testWidgets('cero minutos no inicia', (t) async {
    await abrir(t);
    await t.enterText(find.byType(TextField), '0');
    await grabar(t);
    expect(inicios, isEmpty);
    await t.pumpWidget(const SizedBox());
  }, variant: ios);

  testWidgets('en Android no aparece el campo', (t) async {
    await abrir(t);
    expect(find.byType(TextField), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));
}
