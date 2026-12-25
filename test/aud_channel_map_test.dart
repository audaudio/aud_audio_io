// @license
// Copyright (c) Audanika. All Rights Reserved.
//
// Use of this source code is governed by terms that can be
// found in the LICENSE file in the root of this package.

import 'package:aud_audio_io/aud_audio_io.dart';
import 'package:test/test.dart';

void main() {
  AudChannelRoute route(int bus, int busChannel, int deviceChannel) =>
      AudChannelRoute(
        bus: bus,
        busChannel: busChannel,
        deviceChannel: deviceChannel,
      );

  group('AudChannelRoute', () {
    test('equals a route with the same channels', () {
      expect(route(0, 1, 2), route(0, 1, 2));
      expect(route(0, 1, 2).hashCode, route(0, 1, 2).hashCode);
      expect(route(0, 1, 2), isNot(route(1, 1, 2)));
      expect(route(0, 1, 2), isNot(route(0, 0, 2)));
      expect(route(0, 1, 2), isNot(route(0, 1, 3)));
      expect(route(0, 1, 2).toString(), '0.1 ↔ 2');
    });
  });

  group('AudChannelMap', () {
    test('consecutive() puts one bus behind the other', () {
      expect(
        AudChannelMap.consecutive(const [2, 1, 2]),
        AudChannelMap([
          route(0, 0, 0),
          route(0, 1, 1),
          route(1, 0, 2),
          route(2, 0, 3),
          route(2, 1, 4),
        ]),
      );
    });

    test('stacked() puts every bus on the first channels', () {
      expect(
        AudChannelMap.stacked(const [2, 1]),
        AudChannelMap([
          route(0, 0, 0),
          route(0, 1, 1),
          route(1, 0, 0),
          route(1, 0, 1),
        ]),
      );
    });

    test('withBus() moves one bus and keeps the others', () {
      final map = AudChannelMap.stacked(const [2, 2]);
      expect(
        map.withBus(1, channels: 2, first: 2),
        AudChannelMap([
          route(0, 0, 0),
          route(0, 1, 1),
          route(1, 0, 2),
          route(1, 1, 3),
        ]),
      );
      expect(map, AudChannelMap.stacked(const [2, 2]));
    });

    test('beyond() names the routes a device cannot take', () {
      final map = AudChannelMap.consecutive(const [2, 2]);
      expect(map.beyond(4), isEmpty);
      expect(map.beyond(3), [route(1, 1, 3)]);
      expect(map.beyond(2), [route(1, 0, 2), route(1, 1, 3)]);
    });

    test('equals a map with the same routes in the same order', () {
      final map = AudChannelMap([route(0, 0, 0), route(0, 1, 1)]);
      expect(map, AudChannelMap.consecutive(const [2]));
      expect(map.hashCode, AudChannelMap.consecutive(const [2]).hashCode);
      expect(map, isNot(AudChannelMap([route(0, 0, 0)])));
      expect(map, isNot(AudChannelMap([route(0, 1, 1), route(0, 0, 0)])));
      expect(map.toString(), 'AudChannelMap(0.0 ↔ 0, 0.1 ↔ 1)');
    });

    test('takes as many routes as the C API', () {
      expect(AudChannelMap.maxRoutes, AUD_IO_MAX_ROUTES);
      expect(AudChannelMap.maxDeviceChannels, AUD_IO_MAX_CHANNELS);
    });

    group('check(busChannels, input)', () {
      Matcher refuses(String why) =>
          throwsA(isA<ArgumentError>().having((e) => e.message, 'why', why));

      test('takes what the buses can have', () {
        AudChannelMap.stacked(const [2, 1]).check(const [2, 1]);
        AudChannelMap.consecutive(const [1, 2])
            .check(const [1, 2], input: true);
        const AudChannelMap([]).check(const [2]);
      });

      test('refuses channels that are not there', () {
        expect(
          () => AudChannelMap([route(1, 0, 0)]).check(const [2]),
          refuses('there is no bus 1'),
        );
        expect(
          () => AudChannelMap([route(0, 2, 0)]).check(const [2]),
          refuses('bus 0 has no channel 2'),
        );
        expect(
          () => AudChannelMap([route(0, 0, 32)]).check(const [2]),
          refuses('a device has no channel 32'),
        );
      });

      test('refuses a route twice and an input channel with two', () {
        final twice = AudChannelMap([route(0, 0, 0), route(0, 0, 0)]);
        expect(
          () => twice.check(const [1]),
          refuses('the route 0.0 ↔ 0 is there twice'),
        );
        final two = AudChannelMap([route(0, 0, 0), route(0, 0, 1)])
          ..check(const [1]);
        expect(
          () => two.check(const [1], input: true),
          refuses('the input 0.0 records two channels'),
        );
      });

      test('refuses more routes than there can be', () {
        final many = AudChannelMap([
          for (var i = 0; i < 65; i++) route(i ~/ 32, i % 32, i % 32),
        ]);
        expect(
          () => many.check(const [32, 32, 32]),
          refuses('has more than 64 routes'),
        );
      });
    });
  });
}
