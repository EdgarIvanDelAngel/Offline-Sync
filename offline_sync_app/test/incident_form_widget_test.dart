import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';
import 'package:offline_sync_app/main.dart';

void main() {
  testWidgets(
    'IncidentFormDialog opens, validates, saves, cancels, and survives unmount during async operations',
    (tester) async {
      IncidentFormResult? savedResult;
      var cancelledResult = true;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => Column(
                children: [
                  ElevatedButton(
                    onPressed: () async {
                      savedResult = await showDialog<IncidentFormResult>(
                        context: context,
                        builder: (_) => const IncidentFormDialog(),
                      );
                    },
                    child: const Text('Abrir guardar'),
                  ),
                  ElevatedButton(
                    onPressed: () async {
                      final res = await showDialog<IncidentFormResult>(
                        context: context,
                        builder: (_) => const IncidentFormDialog(),
                      );
                      cancelledResult = res != null;
                    },
                    child: const Text('Abrir cancelar'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      // 1. Abrir, validar, guardar y completar animacion de cierre
      await tester.tap(find.text('Abrir guardar'));
      await tester.pumpAndSettle();
      expect(find.text('Nuevo reporte'), findsOneWidget);

      await tester.enterText(
        find.widgetWithText(TextFormField, 'Título'),
        'Bache en avenida',
      );
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Descripción'),
        'Requiere bacheo urgente',
      );
      await tester.tap(find.text('Guardar'));
      await tester.pumpAndSettle();
      expect(savedResult?.title, 'Bache en avenida');
      expect(savedResult?.description, 'Requiere bacheo urgente');
      expect(tester.takeException(), isNull);

      // 2. Abrir y cancelar
      await tester.tap(find.text('Abrir cancelar'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancelar'));
      await tester.pumpAndSettle();
      expect(cancelledResult, isFalse);
      expect(tester.takeException(), isNull);

      // 3. Desmontar durante operacion asincrona pendiente sin error
      final pendingPick = Completer<String?>();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () {
                  showDialog<IncidentFormResult>(
                    context: context,
                    builder: (_) => IncidentFormDialog(
                      pickImagePath: (ImageSource _) => pendingPick.future,
                    ),
                  );
                },
                child: const Text('Abrir async'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Abrir async'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cámara'));
      await tester.pump();
      await tester.tap(find.text('Cancelar'));
      await tester.pumpAndSettle();
      pendingPick.complete('/tmp/late_photo.jpg');
      await tester.pump();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('ServerConfigDialog opens, saves, and disposes safely', (
    tester,
  ) async {
    String? savedUrl;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => ElevatedButton(
              onPressed: () async {
                savedUrl = await showDialog<String>(
                  context: context,
                  builder: (_) => const ServerConfigDialog(
                    initialUrl: 'http://192.168.0.96:8005',
                  ),
                );
              },
              child: const Text('Config'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Config'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Guardar'));
    await tester.pumpAndSettle();
    expect(savedUrl, 'http://192.168.0.96:8005');
    expect(tester.takeException(), isNull);
  });
}
