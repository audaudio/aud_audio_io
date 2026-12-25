// @license
// Copyright (c) Audanika. All Rights Reserved.
//
// Use of this source code is governed by terms that can be
// found in the LICENSE file in the root of this package.

import 'package:aud_audio_io/aud_audio_io_ffi.dart';
import 'package:aud_audio_io_example/main.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';

// The example on the null device, which makes no sound.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('chooses the channel and the output while it plays', (
    tester,
  ) async {
    await tester.pumpWidget(
      const AudIoExampleApp(backend: AudIoBackend.nullDevice),
    );

    Future<void> choose(String key, String entry) async {
      await tester.tap(
        find.descendant(
          of: find.byKey(Key(key)),
          matching: find.byWidgetPredicate((w) => w is DropdownButton),
        ),
      );
      await tester.pump(const Duration(seconds: 1));
      await tester.tap(find.textContaining(entry).last);
      await tester.pump(const Duration(seconds: 1));
    }

    await tester.tap(find.byKey(const Key('start')));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Stop'), findsOneWidget);
    await choose('channel', 'Channel 2');
    expect(find.text('Channel 2'), findsOneWidget);
    await choose('output', 'Null output');
    expect(find.textContaining('Null output (2)'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.textContaining('out "null:out"'), findsOneWidget);
    expect(find.textContaining('fell back'), findsNothing);
    await tester.tap(find.byKey(const Key('start')));
    await tester.pump();
    expect(find.text('Start'), findsOneWidget);
  });
}
