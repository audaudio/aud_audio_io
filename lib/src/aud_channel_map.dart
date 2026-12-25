// @license
// Copyright (c) Audanika. All Rights Reserved.
//
// Use of this source code is governed by terms that can be
// found in the LICENSE file in the root of this package.

// #############################################################################
/// One route of an [AudChannelMap]: the channel [busChannel] of the bus
/// [bus] plays on, or records from, the channel [deviceChannel] of the
/// device. All count from 0; the panel of an interface counts from 1.
class AudChannelRoute {
  /// Creates a route.
  const AudChannelRoute({
    required this.bus,
    required this.busChannel,
    required this.deviceChannel,
  });

  /// The bus of the render function, from 0.
  final int bus;

  /// The channel of the bus, from 0.
  final int busChannel;

  /// The channel of the device, from 0.
  final int deviceChannel;

  @override
  bool operator ==(Object other) =>
      other is AudChannelRoute &&
      other.bus == bus &&
      other.busChannel == busChannel &&
      other.deviceChannel == deviceChannel;

  @override
  int get hashCode => Object.hash(bus, busChannel, deviceChannel);

  @override
  String toString() => '$bus.$busChannel ↔ $deviceChannel';
}

// #############################################################################
/// Which channels of a device the buses of one direction use.
///
/// Output buses that reach the same device channel add up there, and a bus
/// may go to several. An input channel records one device channel, which may
/// feed several buses. A channel without a route is silent, and so is a
/// route to a channel the device does not have.
class AudChannelMap {
  /// Creates a map of [routes], at most [maxRoutes].
  const AudChannelMap(this.routes);

  /// One bus behind the other: bus 0 from device channel 0 on, bus 1 on the
  /// channels after it. [busChannels] are the widths of the buses.
  factory AudChannelMap.consecutive(List<int> busChannels) {
    final routes = <AudChannelRoute>[];
    var first = 0;
    for (final (bus, channels) in busChannels.indexed) {
      routes.addAll(_busOn(bus, channels, first));
      first += channels;
    }
    return AudChannelMap(List.unmodifiable(routes));
  }

  /// Every bus on the first channels of the device, added up. A bus of one
  /// channel plays on the first two. For outputs: an input channel records
  /// one device channel, which this breaks for a bus of one channel.
  factory AudChannelMap.stacked(List<int> busChannels) => AudChannelMap(
    List.unmodifiable([
      for (final (bus, channels) in busChannels.indexed) ...[
        ..._busOn(bus, channels, 0),
        if (channels == 1)
          AudChannelRoute(bus: bus, busChannel: 0, deviceChannel: 1),
      ],
    ]),
  );

  // ...........................................................................
  /// The most routes of a map, the `AUD_IO_MAX_ROUTES` of the C API.
  static const maxRoutes = 64;

  /// The channels of a device a map can reach, the `AUD_IO_MAX_CHANNELS` of
  /// the C API.
  static const maxDeviceChannels = 32;

  /// The routes.
  final List<AudChannelRoute> routes;

  /// This map with the bus [bus] of [channels] channels on the device
  /// channels from [first] on, and nowhere else.
  AudChannelMap withBus(int bus, {required int channels, required int first}) =>
      AudChannelMap(
        List.unmodifiable([
          for (final route in routes)
            if (route.bus != bus) route,
          ..._busOn(bus, channels, first),
        ]),
      );

  /// Throws an [ArgumentError] unless buses of [busChannels] can have this
  /// map: every route names a channel its bus has and one below
  /// [maxDeviceChannels], none is there twice, there are at most
  /// [maxRoutes], and with [input] each input channel records one device
  /// channel.
  void check(List<int> busChannels, {bool input = false}) {
    Never refuse(String why) => throw ArgumentError.value(this, 'map', why);
    if (routes.length > maxRoutes) refuse('has more than $maxRoutes routes');
    final seen = <AudChannelRoute>{};
    final recorded = <(int, int)>{};
    for (final route in routes) {
      final AudChannelRoute(:bus, :busChannel, :deviceChannel) = route;
      if (bus < 0 || bus >= busChannels.length) refuse('there is no bus $bus');
      if (busChannel < 0 || busChannel >= busChannels[bus]) {
        refuse('bus $bus has no channel $busChannel');
      }
      if (deviceChannel < 0 || deviceChannel >= maxDeviceChannels) {
        refuse('a device has no channel $deviceChannel');
      }
      if (!seen.add(route)) refuse('the route $route is there twice');
      if (input && !recorded.add((bus, busChannel))) {
        refuse('the input $bus.$busChannel records two channels');
      }
    }
  }

  /// The routes to channels a device of [deviceChannels] channels does not
  /// have; they are silent on it.
  List<AudChannelRoute> beyond(int deviceChannels) => List.unmodifiable(
    routes.where((route) => route.deviceChannel >= deviceChannels),
  );

  @override
  bool operator ==(Object other) =>
      other is AudChannelMap &&
      other.routes.length == routes.length &&
      other.routes.indexed.every((entry) => entry.$2 == routes[entry.$1]);

  @override
  int get hashCode => Object.hashAll(routes);

  @override
  String toString() => 'AudChannelMap(${routes.join(', ')})';

  // ...........................................................................
  static Iterable<AudChannelRoute> _busOn(int bus, int channels, int first) =>
      Iterable.generate(
        channels,
        (channel) => AudChannelRoute(
          bus: bus,
          busChannel: channel,
          deviceChannel: first + channel,
        ),
      );
}
