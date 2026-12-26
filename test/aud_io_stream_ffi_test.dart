// @license
// Copyright (c) Audanika. All Rights Reserved.
//
// Use of this source code is governed by terms that can be
// found in the LICENSE file in the root of this package.

import 'dart:ffi';
import 'dart:math';
import 'dart:typed_data';

import 'package:aud_audio_core/aud_audio_core_ffi.dart';
import 'package:aud_audio_core/aud_audio_core_bindings.dart' as core;
import 'package:aud_audio_graph/aud_audio_graph_ffi.dart';
// The graph's render function is the one a client hands the stream.
// ignore: implementation_imports
import 'package:aud_audio_graph/src/aud_audio_graph_bindings_generated.dart'
    as graph_bindings;
import 'package:aud_audio_io/aud_audio_io_ffi.dart';
import 'package:test/test.dart';

void main() {
  group('AudIoStream', () {
    late AudIoSessionFfi session;

    setUp(() {
      session = AudIoSessionFfi(
        backend: AudIoBackend.nullDevice,
        directions: AudIoDirection.duplex,
        manualClock: true,
      );
    });

    tearDown(() => session.dispose());

    Future<AudIoNotification> next(
      AudIoStream stream,
      AudIoNotificationType type,
    ) => stream.notifications
        .firstWhere((n) => n.type == type)
        .timeout(const Duration(seconds: 5));

    Future<void> waitFor(AudIoStream stream, AudIoState state) async {
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (stream.state != state) {
        if (DateTime.now().isAfter(deadline)) fail('never ${state.name}');
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
    }

    double peak(Float32List samples) =>
        samples.fold(0, (a, b) => max(a, b.abs()));

    test('withWorkgroup() has none for the null device', () {
      final stream = session.open(
        const AudIoStreamConfig(),
        render: AudIoStreamFfi.sineRender,
      );
      expect(stream.withWorkgroup((workgroup) => workgroup), nullptr);
      stream.close();
      expect(
        () => stream.withWorkgroup((_) => 0),
        throwsA(isA<AudIoException>()),
      );
    });

    test('open() gets a format and runs the sine', () async {
      final stream = session.open(
        const AudIoStreamConfig(maxFrames: 128),
        render: AudIoStreamFfi.sineRender,
      );
      expect(stream.id, 1);
      expect(stream.pointer.address, isNot(0));
      expect(stream.session, session);
      expect(stream.state, AudIoState.stopped);
      final format = stream.format;
      expect(format.direction, AudIoDirection.output);
      expect(format.sampleRate, 48000);
      expect(format.outputChannels, 2);
      expect(format.inputChannels, 0);
      expect(format.maxFrames, 128);
      expect(format.bufferFrames, 256);
      expect(format.generation, 1);
      expect(format.timeSource, AudTimeSource.hardware);
      expect(format.outputDeviceId, 'null:out');
      expect(format.backend, 'null');
      final started = next(stream, AudIoNotificationType.started);
      stream.start();
      expect(stream.state, AudIoState.running);
      final output = stream.debugProcess(
        frames: 480,
        hostTimeNs: AudClock.nowNs(),
      );
      expect(output.length, 960);
      expect(peak(output), closeTo(0.1, 0.001));
      expect((await started).elapsed, Duration.zero);
      final counters = stream.counters;
      expect(counters.state, AudIoState.running);
      expect(counters.callbacks, 1);
      expect(counters.renders, 4);
      expect(counters.lastTime.hostTimeSource, AudTimeSource.hardware);
      stream.resetCounters();
      expect(stream.counters.callbacks, 0);
      final stopped = next(stream, AudIoNotificationType.stopped);
      stream.stop();
      expect((await stopped).reason, AudIoReason.request);
    });

    test('a duplex stream hands the input to the render function', () {
      final stream = session.open(
        const AudIoStreamConfig(direction: AudIoDirection.duplex),
        render: AudIoStreamFfi.thruRender,
      );
      stream.start();
      final input = Float32List.fromList([
        for (var i = 0; i < 64; i++) i / 100,
      ]);
      final output = stream.debugProcess(
        frames: 32,
        hostTimeNs: AudClock.nowNs(),
        input: input,
      );
      expect(output, input);
    });

    test('a wide device is opened whole under a bus of two', () {
      session.inject(AudIoFault.hotPlug, 8);
      final stream = session.open(
        const AudIoStreamConfig(outputDeviceId: 'null:usb:1'),
        render: AudIoStreamFfi.sineRender,
      );
      expect(stream.format.outputChannels, 2);
      expect(stream.format.deviceOutputChannels, 8);
      expect(stream.format.deviceInputChannels, 0);
      stream.start();
      final output = stream.debugProcess(
        frames: 480,
        hostTimeNs: AudClock.nowNs(),
      );
      expect(output.length, 480 * 8);
      Float32List channel(int c) => Float32List.fromList([
        for (var f = 0; f < 480; f++) output[f * 8 + c],
      ]);
      expect(peak(channel(0)), closeTo(0.1, 0.001));
      expect(peak(channel(1)), closeTo(0.1, 0.001));
      for (var c = 2; c < 8; c++) {
        expect(peak(channel(c)), 0);
      }
    });

    group('setDevices(output, input)', () {
      test('changes the device while the stream plays', () async {
        session.inject(AudIoFault.hotPlug, 8);
        final stream = session.open(
          const AudIoStreamConfig(),
          render: AudIoStreamFfi.sineRender,
        )..start();
        var recovered = next(stream, AudIoNotificationType.recovered);
        stream.setDevices(output: 'null:usb:1');
        await recovered;
        expect(stream.format.outputDeviceId, 'null:usb:1');
        expect(stream.format.outputFellBack, isFalse);

        recovered = next(stream, AudIoNotificationType.recovered);
        session.inject(AudIoFault.hotPlug);
        await recovered;
        expect(stream.format.outputDeviceId, 'null:out');
        expect(stream.format.outputFellBack, isTrue);
        expect(stream.format.inputFellBack, isFalse);

        recovered = next(stream, AudIoNotificationType.recovered);
        stream.setDevices();
        await recovered;
        expect(stream.format.outputFellBack, isFalse);
      });

      test('refuses a device that is not there', () {
        final stream = session.open(
          const AudIoStreamConfig(),
          render: AudIoStreamFfi.sineRender,
        );
        final noDevice = throwsA(
          isA<AudIoException>().having(
            (e) => e.codeName,
            'codeName',
            'AUD_IO_ERROR_NO_DEVICE',
          ),
        );
        expect(() => stream.setDevices(output: 'nowhere'), noDevice);
      });

      test('looks into the devices of the platform where Dart lists them', () {
        final listing = AudIoSessionFfi(
          backend: AudIoBackend.nullDevice,
          directions: AudIoDirection.duplex,
          manualClock: true,
          platform: const _ListingPlatform(),
        );
        addTearDown(listing.dispose);
        final stream = listing.open(
          const AudIoStreamConfig(),
          render: AudIoStreamFfi.sineRender,
        );
        expect(
          () => stream.setDevices(output: 'null:out2'),
          throwsA(
            isA<AudIoException>().having(
              (e) => e.message,
              'message',
              'There is no device null:out2.',
            ),
          ),
        );
        stream.setDevices(output: 'null:out');
      });
    });

    group('with buses and a map', () {
      const bus34 = AudChannelMap([
        AudChannelRoute(bus: 0, busChannel: 0, deviceChannel: 2),
        AudChannelRoute(bus: 0, busChannel: 1, deviceChannel: 3),
      ]);
      const bus56 = AudChannelMap([
        AudChannelRoute(bus: 0, busChannel: 0, deviceChannel: 4),
        AudChannelRoute(bus: 0, busChannel: 1, deviceChannel: 5),
      ]);

      // The device channels that sound in the block after the next.
      Set<int> sounding(AudIoStream stream) {
        final channels = stream.format.deviceOutputChannels;
        late Float32List output;
        for (var i = 0; i < 2; i++) {
          output = stream.debugProcess(
            frames: 480,
            hostTimeNs: AudClock.nowNs(),
          );
        }
        return {
          for (var i = 0; i < output.length; i++)
            if (output[i] != 0) i % channels,
        };
      }

      test('setOutputMap(map) moves a bus while the stream plays', () {
        session.inject(AudIoFault.hotPlug, 8);
        final stream = session.open(
          const AudIoStreamConfig(
            outputDeviceId: 'null:usb:1',
            outputBuses: [2],
          ),
          render: AudIoStreamFfi.sineRender,
        )..start();
        expect(stream.format.outputChannels, 2);
        expect(sounding(stream), {0, 1});
        stream.setOutputMap(bus34);
        expect(sounding(stream), {2, 3});
      });

      test('setInputMap(map) picks the input of a bus', () {
        session.inject(AudIoFault.hotPlug, 8);
        final stream = session.open(
          const AudIoStreamConfig(
            direction: AudIoDirection.duplex,
            outputDeviceId: 'null:usb:1',
            inputDeviceId: 'null:usb:1',
            outputBuses: [1],
            inputBuses: [1],
          ),
          render: AudIoStreamFfi.thruRender,
        )..start();
        stream.setInputMap(
          const AudChannelMap([
            AudChannelRoute(bus: 0, busChannel: 0, deviceChannel: 4),
          ]),
        );
        final input = Float32List(480 * 8);
        for (var f = 0; f < 480; f++) {
          input[f * 8 + 4] = 0.5;
        }
        late Float32List output;
        for (var i = 0; i < 2; i++) {
          output = stream.debugProcess(
            frames: 480,
            hostTimeNs: AudClock.nowNs(),
            input: input,
          );
        }
        expect(output[479 * 8], 0.5);
      });

      test('refuses a map its buses cannot take and keeps the old one', () {
        session.inject(AudIoFault.hotPlug, 8);
        final stream = session.open(
          const AudIoStreamConfig(
            outputDeviceId: 'null:usb:1',
            outputBuses: [2],
            outputMap: bus34,
          ),
          render: AudIoStreamFfi.sineRender,
        )..start();
        final refused = throwsA(isA<AudIoException>());
        expect(
          () => stream.setOutputMap(AudChannelMap.consecutive(const [2, 2])),
          refused,
        );
        expect(() => stream.setInputMap(bus34), refused);
        expect(sounding(stream), {2, 3});
      });

      test('refuses a map of a stream without buses', () {
        final stream = session.open(
          const AudIoStreamConfig(),
          render: AudIoStreamFfi.sineRender,
        );
        expect(
          () => stream.setOutputMap(bus34),
          throwsA(isA<AudIoException>()),
        );
      });

      test('keeps back the inputs a listed device does not have', () {
        final listing = AudIoSessionFfi(
          backend: AudIoBackend.nullDevice,
          directions: AudIoDirection.duplex,
          manualClock: true,
          platform: const _ListingPlatform(),
        );
        addTearDown(listing.dispose);
        listing.inject(AudIoFault.hotPlug, 8);
        final stream = listing.open(
          const AudIoStreamConfig(
            direction: AudIoDirection.duplex,
            inputDeviceId: 'null:usb:1',
            outputBuses: [1],
            inputBuses: [1],
          ),
          render: AudIoStreamFfi.thruRender,
        )..start();
        // The last frame of the monitor with 0.5 on every input channel.
        double monitored(int deviceChannel) {
          stream.setInputMap(
            AudChannelMap([
              AudChannelRoute(
                bus: 0,
                busChannel: 0,
                deviceChannel: deviceChannel,
              ),
            ]),
          );
          final input = Float32List(480 * 8)..fillRange(0, 480 * 8, 0.5);
          late Float32List output;
          for (var i = 0; i < 2; i++) {
            output = stream.debugProcess(
              frames: 480,
              hostTimeNs: AudClock.nowNs(),
              input: input,
            );
          }
          return output[479 * 2];
        }

        expect(monitored(5), 0.5);
        expect(monitored(6), 0);
      });

      test('keeps back the routes a listed device cannot take', () async {
        // The platform lists the interface with four channels: what the
        // system would fold into the first two stays silent.
        final listing = AudIoSessionFfi(
          backend: AudIoBackend.nullDevice,
          directions: AudIoDirection.duplex,
          manualClock: true,
          platform: const _ListingPlatform(),
        );
        addTearDown(listing.dispose);
        listing.inject(AudIoFault.hotPlug, 8);
        final stream = listing.open(
          const AudIoStreamConfig(
            outputDeviceId: 'null:usb:1',
            outputBuses: [2],
            outputMap: bus56,
          ),
          render: AudIoStreamFfi.sineRender,
        )..start();
        expect(sounding(stream), isEmpty);
        stream.setOutputMap(bus34);
        expect(sounding(stream), {2, 3});

        // The default device, of which nothing is known, gets them all; the
        // null device is one of two channels.
        stream.setOutputMap(bus56);
        final recovered = next(stream, AudIoNotificationType.recovered);
        stream.setDevices(output: 'null:out');
        await recovered;
        expect(sounding(stream), isEmpty);
        stream.setOutputMap(AudChannelMap.consecutive(const [2]));
        expect(sounding(stream), {0, 1});
      });

      test('gives a listed device the routes it takes, in one go', () async {
        final listing = AudIoSessionFfi(
          backend: AudIoBackend.nullDevice,
          directions: AudIoDirection.duplex,
          manualClock: true,
          platform: const _ListingPlatform(),
        );
        addTearDown(listing.dispose);
        listing.inject(AudIoFault.hotPlug, 8);
        final stream = listing.open(
          AudIoStreamConfig(
            direction: AudIoDirection.duplex,
            inputBuses: const [2],
            // The platform lists six inputs.
            inputMap: const AudChannelMap([
              AudChannelRoute(bus: 0, busChannel: 0, deviceChannel: 5),
              AudChannelRoute(bus: 0, busChannel: 1, deviceChannel: 6),
            ]),
            outputBuses: const [2],
            // On 3 and 4, and on 5 and 6, which the platform does not list.
            outputMap: AudChannelMap([...bus34.routes, ...bus56.routes]),
          ),
          render: AudIoStreamFfi.thruRender,
        )..start();
        final recovered = next(stream, AudIoNotificationType.recovered);
        stream.setDevices(output: 'null:usb:1', input: 'null:usb:1');
        await recovered;
        expect(stream.counters.recoveries, 1);
        // The inputs 6 and 7 sound: 6 comes back on 3, 7 is kept back.
        final input = Float32List(480 * 8);
        for (var i = 0; i < input.length; i++) {
          if (i % 8 >= 5 && i % 8 <= 6) input[i] = 0.5;
        }
        final output = stream.debugProcess(
          frames: 480,
          hostTimeNs: AudClock.nowNs(),
          input: input,
        );
        expect(output.sublist(479 * 8), [0, 0, 0.5, 0, 0, 0, 0, 0]);
      });
    });

    test('an input stream has no output', () {
      final stream = session.open(
        const AudIoStreamConfig(direction: AudIoDirection.input),
        render: AudIoStreamFfi.thruRender,
      );
      stream.start();
      expect(
        stream.debugProcess(frames: 32, hostTimeNs: AudClock.nowNs()),
        isEmpty,
      );
      expect(stream.format.inputDeviceId, 'null:in');
    });

    test('refuses what the state does not allow', () {
      final stream = session.open(
        const AudIoStreamConfig(),
        render: AudIoStreamFfi.sineRender,
      );
      expect(
        stream.stop,
        throwsA(
          isA<AudIoException>().having((e) => e.code, 'code', AUD_ERROR_STATE),
        ),
      );
      expect(
        () => stream.debugProcess(frames: 1, hostTimeNs: 0),
        throwsA(isA<AudIoException>()),
      );
      stream.start();
      expect(
        stream.start,
        throwsA(
          isA<AudIoException>().having(
            (e) => e.message,
            'message',
            'Could not start the stream: AUD_ERROR_STATE',
          ),
        ),
      );
      expect(() => stream.acknowledge(7), throwsA(isA<AudIoException>()));
    });

    test('open() refuses an unknown device', () {
      expect(
        () => session.open(
          const AudIoStreamConfig(outputDeviceId: 'nowhere'),
          render: AudIoStreamFfi.sineRender,
        ),
        throwsA(
          isA<AudIoException>().having(
            (e) => e.codeName,
            'codeName',
            'AUD_IO_ERROR_NO_DEVICE',
          ),
        ),
      );
      expect(session.streams, isEmpty);
    });

    test(
      'holds the renderer after a format change until acknowledged',
      () async {
        final stream = session.open(
          const AudIoStreamConfig(),
          render: AudIoStreamFfi.sineRender,
        );
        stream.start();
        var host = AudClock.nowNs();
        stream.debugProcess(frames: 256, hostTimeNs: host);
        final changed = next(stream, AudIoNotificationType.formatChanged);
        session.inject(AudIoFault.sampleRate, 44100);
        final notification = await changed;
        expect(notification.generation, 2);
        expect(notification.sampleRate, 44100);
        await waitFor(stream, AudIoState.running);
        host += 100000000;
        final held = stream.debugProcess(frames: 256, hostTimeNs: host);
        expect(peak(held), 0);
        expect(stream.counters.heldBlocks, 1);
        stream.acknowledge(notification.generation);
        host += 100000000;
        final played = stream.debugProcess(frames: 256, hostTimeNs: host);
        expect(peak(played), closeTo(0.1, 0.002));
        expect(stream.format.sampleRate, 44100);
      },
    );

    test('close() closes once and refuses further calls', () {
      final stream = session.open(
        const AudIoStreamConfig(),
        render: AudIoStreamFfi.sineRender,
      );
      stream.start();
      stream.close();
      expect(stream.isClosed, isTrue);
      expect(session.streams, isEmpty);
      stream.close();
      final calls = <void Function()>[
        () => stream.state,
        () => stream.format,
        () => stream.counters,
        stream.start,
        stream.stop,
        () => stream.acknowledge(1),
        stream.resetCounters,
        stream.setDevices,
        () => stream.setOutputMap(const AudChannelMap([])),
        () => stream.setInputMap(const AudChannelMap([])),
        () => stream.debugProcess(frames: 1, hostTimeNs: 0),
      ];
      for (final call in calls) {
        expect(
          call,
          throwsA(
            isA<AudIoException>().having(
              (e) => e.message,
              'message',
              'The stream is closed.',
            ),
          ),
        );
      }
    });

    test('AudIoStreamFfi.open() refuses a disposed session', () {
      session.dispose();
      expect(
        () => AudIoStreamFfi.open(
          session,
          const AudIoStreamConfig(),
          render: AudIoStreamFfi.sineRender,
        ),
        throwsA(isA<AudIoException>()),
      );
    });

    group('with an AudGraph', () {
      int risingCrossings(Float32List samples) {
        var count = 0;
        for (var i = 1; i < samples.length; i++) {
          if (samples[i - 1] < 0 && samples[i] >= 0) count++;
        }
        return count;
      }

      test('renders the graph and runs its route-change sequence', () async {
        final graph = AudGraphFfi(maxFrames: 256, outputChannels: const [1]);
        addTearDown(graph.dispose);
        final osc = graph.createNode('aud.graph.oscillator');
        graph.transaction((tx) => tx.connect(osc, graph.io));
        final stream = session.open(
          AudIoStreamConfig(outputChannels: 1, maxFrames: graph.maxFrames),
          render:
              Native.addressOf<NativeFunction<core.AudRenderFunctionFunction>>(
                graph_bindings.aud_graph_render,
              ),
          user: graph.pointer.cast(),
        );
        graph.prepare(
          sampleRate: stream.format.sampleRate,
          maxFrames: stream.format.maxFrames,
        );
        graph.start();
        graph.transport(const AudTransportRequest.start());
        stream.start();

        // One second at 48 kHz in device callbacks of 480 frames.
        var host = AudClock.nowNs();
        Float32List play(double rate) {
          final second = Float32List(rate.round());
          for (var done = 0; done < second.length; done += 480) {
            final frames = min(480, second.length - done);
            second.setAll(
              done,
              stream.debugProcess(frames: frames, hostTimeNs: host),
            );
            host += (frames * 1e9 / rate).round();
          }
          return second;
        }

        final before = play(48000);
        expect(risingCrossings(before), inInclusiveRange(439, 441));
        final beat = graph.transportState.beat;
        expect(beat, greaterThan(0));

        // The device switches to 44.1 kHz: the client runs the graph's
        // route-change sequence and acknowledges the new format.
        final changed = next(stream, AudIoNotificationType.formatChanged);
        session.inject(AudIoFault.sampleRate, 44100);
        final notification = await changed;
        graph.suspend();
        graph.prepare(
          sampleRate: stream.format.sampleRate,
          maxFrames: stream.format.maxFrames,
        );
        graph.resume();
        stream.acknowledge(notification.generation);
        await waitFor(stream, AudIoState.running);

        final after = play(44100);
        expect(graph.sampleRate, 44100);
        expect(risingCrossings(after), inInclusiveRange(439, 441));
        // The transport kept its position and runs on.
        expect(graph.transportState.beat, greaterThan(beat));
        // The device was open again within the 500 ms of lifecycle-001,
        // measured on the host clock; the manual clock of the callbacks
        // runs ahead of it.
        expect(
          notification.elapsed,
          lessThan(const Duration(milliseconds: 500)),
        );
        expect(stream.counters.renderErrors, 0);
      });
    });
  });
}

// A platform whose devices Dart lists, as on Android.
class _ListingPlatform extends AudIoPlatform {
  const _ListingPlatform() : super.native();

  @override
  List<AudIoDevice> devices() => const [
    AudIoDevice(
      id: 'null:out',
      name: 'Null output',
      directions: AudIoDirection.output,
      route: AudIoRoute.virtual,
    ),
    AudIoDevice(
      id: 'null:usb:1',
      name: 'Null interface',
      directions: AudIoDirection.duplex,
      route: AudIoRoute.usb,
      maxOutputChannels: 4,
      maxInputChannels: 6,
    ),
  ];
}
