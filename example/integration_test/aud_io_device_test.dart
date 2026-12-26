// @license
// Copyright (c) Audanika. All Rights Reserved.
//
// Use of this source code is governed by terms that can be
// found in the LICENSE file in the root of this package.

import 'dart:io';

import 'package:aud_audio_core/aud_audio_core_ffi.dart';
import 'package:aud_audio_io/aud_audio_io_ffi.dart';
// The Android platform is internal; the test reads its focus.
// ignore: implementation_imports
import 'package:aud_audio_io/src/android/aud_io_android_platform.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'aud_io_aggregate.dart';

// Runs the platform backend on a simulator, an emulator or a device:
// `flutter test integration_test -d <device>`. It proves that the code runs
// there; the budgets need the reference devices (ticket 21).
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  late AudIoSessionFfi session;

  setUp(() => session = AudIoSessionFfi(directions: AudIoDirection.duplex));
  tearDown(() => session.dispose());

  Future<AudIoCounters> play(AudIoStream stream) async {
    stream.start();
    await Future<void>.delayed(const Duration(seconds: 2));
    final counters = stream.counters;
    stream.stop();
    return counters;
  }

  testWidgets('lists the devices of the platform', (tester) async {
    final devices = session.devices;
    expect(devices.where((d) => d.directions.hasOutput), isNotEmpty);
    // ignore: avoid_print
    print('backend ${session.backendName}: $devices');
  });

  testWidgets('names the workgroup of its audio thread', (tester) async {
    final stream = session.open(
      const AudIoStreamConfig(),
      render: AudIoStreamFfi.sineRender,
    );
    final address = stream.withWorkgroup((workgroup) => workgroup.address);
    expect(address, Platform.isIOS || Platform.isMacOS ? isNot(0) : 0);
    stream.close();
  });

  testWidgets('plays an output stream with stream times', (tester) async {
    final stream = session.open(
      const AudIoStreamConfig(),
      render: AudIoStreamFfi.sineRender,
    );
    final format = stream.format;
    final counters = await play(stream);
    // ignore: avoid_print
    print(
      '$format\ncallbacks ${counters.callbacks}, '
      'frames ${counters.callbackFramesMin}..${counters.callbackFramesMax}, '
      'period ${(counters.periodMeanNs / 1e6).toStringAsFixed(2)} ms, '
      'late ${counters.lateCallbacks}, xruns ${counters.xruns}, '
      'latency out ${counters.lastTime.outputLatencyFrames}, '
      'source ${counters.lastTime.hostTimeSource.name}, '
      'jitter max ${counters.hostTimeJitterMaxNs} ns',
    );
    expect(format.sampleRate, greaterThan(0));
    expect(format.outputChannels, greaterThan(0));
    expect(counters.callbacks, greaterThan(10));
    expect(counters.renderErrors, 0);
    expect(counters.lastTime.hostTimeSource, isNot(AudTimeSource.none));
    expect(counters.lastTime.sampleRate, format.sampleRate);
  });

  testWidgets('runs a duplex stream when the microphone is allowed', (
    tester,
  ) async {
    if (session.permission != AudIoPermission.granted) {
      markTestSkipped('no microphone permission on this device');
      return;
    }
    // A Windows PC without a microphone, or a Remote Desktop session that
    // does not pass one through, has no input endpoint.
    if (!session.devices.any((d) => d.directions.hasInput)) {
      markTestSkipped('no input device on this device');
      return;
    }
    final stream = session.open(
      const AudIoStreamConfig(direction: AudIoDirection.duplex),
      render: AudIoStreamFfi.thruRender,
    );
    final format = stream.format;
    final counters = await play(stream);
    // ignore: avoid_print
    print(
      '$format\ncallbacks ${counters.callbacks}, '
      'frames ${counters.callbackFramesMin}..${counters.callbackFramesMax}, '
      'latency out ${counters.lastTime.outputLatencyFrames} '
      'in ${counters.lastTime.inputLatencyFrames}, '
      'xruns ${counters.xruns}, state ${counters.state.name}',
    );
    expect(counters.callbacks, greaterThan(10));
    expect(format.inputChannels, greaterThan(0));
  });

  group('chooses the devices of a Mac', () {
    // The virtual devices of other programs are left out: some do not answer
    // when they are opened.
    Iterable<AudIoDevice> hardware() => session.devices.where(
      (d) =>
          d.directions.hasOutput &&
          d.maxOutputChannels == 2 &&
          const {
            AudIoRoute.speaker,
            AudIoRoute.wiredHeadphones,
            AudIoRoute.line,
            AudIoRoute.usb,
          }.contains(d.route),
    );

    // Plays silence: no route leads from the sine to a channel.
    AudIoStreamFfi openSilent({String? device, int channels = 2}) =>
        session.open(
          AudIoStreamConfig(
            outputDeviceId: device,
            outputBuses: [channels],
            outputMap: const AudChannelMap([]),
            followFormat: true,
          ),
          render: AudIoStreamFfi.sineRender,
        );

    // Waits until [stream] plays on [device] and compares it with the HAL.
    Future<void> expectOn(
      AudIoStream stream,
      String device,
      int channels,
      String what,
    ) async {
      final watch = Stopwatch()..start();
      while (stream.format.outputDeviceId != device ||
          stream.state != AudIoState.running) {
        if (watch.elapsed > const Duration(seconds: 10)) {
          fail('$what: ${stream.state.name} on ${stream.format}');
        }
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      final elapsed = watch.elapsedMilliseconds;
      final callbacks = stream.counters.callbacks;
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(stream.counters.callbacks, greaterThan(callbacks + 5));
      expect(stream.counters.renderErrors, 0);
      final format = stream.format;
      expect(format.outputDeviceId, device);
      expect(format.deviceOutputChannels, channels);
      expect(format.sampleRate, halSampleRateOf(device));
      // ignore: avoid_print
      print(
        '$what: $device after $elapsed ms, $channels channels, '
        '${format.sampleRate.round()} Hz, buffer ${format.bufferFrames}, '
        'xruns ${stream.counters.xruns}',
      );
    }

    // The devices the HAL lists after an aggregate was made.
    Future<AudIoAggregate> aggregateOf(List<String> devices) async {
      final aggregate = AudIoAggregate.of(devices);
      addTearDown(aggregate.dispose);
      for (var i = 0; i < 200; i++) {
        if (session.devices.any((d) => d.id == aggregate.uid)) break;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      return aggregate;
    }

    testWidgets('every built-in and USB output, and back', (tester) async {
      final outputs = [for (final d in hardware()) d.id];
      if (outputs.isEmpty) {
        markTestSkipped('no built-in or USB output of two channels');
        return;
      }
      final first = outputs.first;
      // An aggregate of the first is another device also on a Mac that has
      // one output only.
      final aggregate = await aggregateOf([first]);
      final stream = openSilent(device: first)..start();
      await expectOn(stream, first, 2, 'opened');
      int workgroup() => stream.withWorkgroup((group) => group.address);
      final ofFirst = workgroup();
      expect(ofFirst, isNot(0));
      final told = <AudIoNotificationType>[];
      final listening = stream.notifications.listen((n) => told.add(n.type));
      addTearDown(listening.cancel);
      for (final device in [...outputs.skip(1), aggregate.uid]) {
        final sameFormat = halSampleRateOf(device) == stream.format.sampleRate;
        told.clear();
        stream.setDevices(output: device);
        await expectOn(stream, device, 2, 'chosen');
        // Another device, another workgroup, whatever the format does; the
        // start tells of it in either case.
        expect(workgroup(), isNot(ofFirst));
        expect(told, contains(AudIoNotificationType.started));
        expect(told.contains(AudIoNotificationType.formatChanged), !sameFormat);
        // ignore: avoid_print
        print('told: ${told.map((t) => t.name).join(', ')}');
        stream.setDevices(output: first);
        await expectOn(stream, first, 2, 'back');
        expect(workgroup(), ofFirst);
      }
      expect(stream.format.outputFellBack, isFalse);
    }, skip: !Platform.isMacOS);

    testWidgets('a device that goes gives way to the default', (tester) async {
      final outputs = [for (final d in hardware()) d.id];
      final fallback = session.devices
          .where((d) => d.isDefaultOutput)
          .firstOrNull;
      if (outputs.isEmpty || !outputs.contains(fallback?.id)) {
        markTestSkipped('the default output is not built in or on USB');
        return;
      }
      final aggregate = await aggregateOf([outputs.first]);
      final stream = openSilent(device: aggregate.uid)..start();
      await expectOn(stream, aggregate.uid, 2, 'opened');
      aggregate.dispose();
      await expectOn(stream, fallback!.id, 2, 'fallen back');
      expect(stream.format.outputFellBack, isTrue);
    }, skip: !Platform.isMacOS);

    testWidgets('opens four channels of two devices as one', (tester) async {
      final outputs = hardware().toList();
      if (!outputs.any((d) => d.route == AudIoRoute.usb) ||
          outputs.length < 2) {
        markTestSkipped('no USB output of two channels beside another one');
        return;
      }
      final usb = outputs.firstWhere((d) => d.route == AudIoRoute.usb);
      final other = outputs.firstWhere((d) => d.id != usb.id);
      final aggregate = await aggregateOf([other.id, usb.id]);
      final stream = openSilent(device: aggregate.uid, channels: 4)..start();
      await expectOn(stream, aggregate.uid, 4, 'opened');
    }, skip: !Platform.isMacOS);
  });

  testWidgets('holds the audio focus on Android while a stream plays', (
    tester,
  ) async {
    if (!Platform.isAndroid) {
      markTestSkipped('the audio focus is Android');
      return;
    }
    final platform = session.platform as AudIoAndroidPlatform;
    final stream = session.open(
      const AudIoStreamConfig(),
      render: AudIoStreamFfi.sineRender,
    );
    stream.start();
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(platform.hasFocus, isTrue);
    stream.stop();
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(platform.hasFocus, isFalse);
  });
}
