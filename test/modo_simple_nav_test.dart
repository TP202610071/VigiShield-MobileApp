import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:vigishield_mobile_app/core/i18n/app_localizations.dart';
import 'package:vigishield_mobile_app/core/storage/auth_storage.dart';
import 'package:vigishield_mobile_app/widgets/vs_bottom_nav.dart';

void main() {
  testWidgets('modo simple: Cámara, Grabaciones y Ajustes; el toque da la rama del router', (tester) async {
    int? tocada;
    await tester.pumpWidget(ChangeNotifierProvider(
      create: (_) => LocaleProvider(AuthStorage(), AppLocale.es),
      child: MaterialApp(
        home: Scaffold(
          bottomNavigationBar: VsBottomNav(currentIndex: 1, ramas: const [1, 4, 3], onTap: (i) => tocada = i),
        ),
      ),
    ));
    expect(find.text('Grabaciones'), findsOneWidget);
    expect(find.text('Inicio'), findsNothing);
    expect(find.text('Historial'), findsNothing);
    await tester.tap(find.text('Grabaciones'));
    expect(tocada, 4);
  });
}
