// @license
// Copyright (c) Audanika. All Rights Reserved.
//
// Use of this source code is governed by terms that can be
// found in the LICENSE file in the root of this package.

import 'dart:ffi';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:aud_audio_core/aud_audio_core_bindings.dart' as core;
import 'package:ffi/ffi.dart';

import 'aud_audio_io_bindings_generated.dart' as bindings;
import 'aud_channel_map.dart';
import 'aud_io_counters.dart';
import 'aud_io_device.dart';
import 'aud_io_exception.dart';
import 'aud_io_notification.dart';
import 'aud_io_native_conversions.dart';
import 'aud_io_session_ffi.dart';
import 'aud_io_stream.dart';
import 'aud_io_state.dart';
import 'aud_io_stream_config.dart';
import 'aud_io_stream_format.dart';

// #############################################################################
/// A stream of a session: plays and records on its devices and calls a
/// native render function from its audio thread with planar blocks of at
/// most [AudIoStreamFormat.maxFrames] frames, each with its stream time.
///
/// The render function is native, e.g. `aud_graph_render` of
/// aud_audio_graph with the graph's pointer as user:
///
/// ```dart
/// final stream = session.open(
///   AudIoStreamConfig(maxFrames: graph.maxFrames),
///   render: Native.addressOf(graphBindings.aud_graph_render),
///   user: graph.pointer.cast(),
/// );
/// ```
///
/// The stream recovers from losses and changes of its device on its own and
/// reports each case in [notifications]. After
/// [AudIoNotificationType.formatChanged] it plays silence until the client
/// prepared its renderer for the new [format] and called [acknowledge].
class AudIoStreamFfi implements AudIoStream {
  /// Opens a stream of [session] in the stopped state.
  ///
  /// - [config] what the stream asks for
  /// - [render] the native render function, called on the audio thread
  /// - [user] handed to [render], e.g. the native graph
  AudIoStreamFfi.open(
    this.session,
    AudIoStreamConfig config, {
    required core.AudRenderFunction render,
    Pointer<Void>? user,
  }) : _output = _Side(
         bindings.AUD_IO_OUTPUT,
         config.outputDeviceId,
         config.outputBuses,
         config.outputMap,
       ),
       _input = _Side(
         bindings.AUD_IO_INPUT,
         config.inputDeviceId,
         config.inputBuses,
         config.inputMap,
       ) {
    if (session.isDisposed) {
      throw const AudIoException(
        core.AUD_ERROR_STATE,
        'The session is disposed.',
      );
    }
    _pointer = using((arena) {
      final native = config.toNative(
        arena,
        render: render,
        user: user,
        outputMap: _reachable(_output, deviceId: _output.deviceId),
        inputMap: _reachable(_input, deviceId: _input.deviceId),
      );
      final result = arena<Int32>();
      final pointer = bindings.aud_io_stream_open(
        session.pointer,
        native,
        result,
      );
      AudIoException.check(result.value, 'open the stream');
      return pointer;
    });
    id = bindings.aud_io_stream_id(_pointer);
    session.adopt(this);
  }

  // ...........................................................................
  /// A render function that plays a 440 Hz sine at -20 dBFS: the smoke
  /// signal of the package.
  static core.AudRenderFunction get sineRender =>
      Native.addressOf<NativeFunction<core.AudRenderFunctionFunction>>(
        bindings.aud_io_sine_render,
      );

  /// A render function that copies the input into the output: a monitor.
  static core.AudRenderFunction get thruRender =>
      Native.addressOf<NativeFunction<core.AudRenderFunctionFunction>>(
        bindings.aud_io_thru_render,
      );

  // ...........................................................................
  /// The session of the stream.
  @override
  final AudIoSessionFfi session;

  /// The id that names the stream in notifications.
  @override
  late final int id;

  /// The native stream.
  Pointer<bindings.AudIoStream> get pointer => _pointer;

  /// Whether [close] ran.
  @override
  bool get isClosed => _pointer == nullptr;

  /// The state of the stream.
  @override
  AudIoState get state {
    _checkOpen();
    return AudIoState.fromCode(
      AudIoException.check(
        bindings.aud_io_stream_state(_pointer),
        'read the state',
      ),
    );
  }

  /// What the stream got from its device.
  @override
  AudIoStreamFormat get format {
    _checkOpen();
    final native = calloc<bindings.AudIoStreamFormat>();
    try {
      native.ref.struct_size = sizeOf<bindings.AudIoStreamFormat>();
      AudIoException.check(
        bindings.aud_io_stream_format(_pointer, native),
        'read the format',
      );
      return native.ref.toDart();
    } finally {
      calloc.free(native);
    }
  }

  /// The workgroup of the audio thread, an `os_workgroup_t`, on iOS and
  /// macOS; [nullptr] elsewhere, on the null device and while the stream has no
  /// device. A thread that renders for a block of the stream joins it, so that
  /// the system runs it by the deadline of the device. [use] retains it if it
  /// keeps it.
  ///
  /// It holds until the stream opens a device anew, also when the [format]
  /// stays: after a loss, after [setDevices], on iOS also after a new map. Ask
  /// again after every [AudIoNotificationType.started], which a stream that
  /// runs reports each time, and after [AudIoNotificationType.routeChanged].
  T withWorkgroup<T>(T Function(Pointer<Void> workgroup) use) {
    _checkOpen();
    final workgroup = bindings.aud_io_stream_workgroup(_pointer);
    try {
      return use(workgroup);
    } finally {
      bindings.aud_io_workgroup_release(workgroup);
    }
  }

  /// The counters since the stream opened or since [resetCounters].
  @override
  AudIoCounters get counters {
    _checkOpen();
    final native = calloc<bindings.AudIoCounters>();
    try {
      native.ref.struct_size = sizeOf<bindings.AudIoCounters>();
      AudIoException.check(
        bindings.aud_io_stream_counters(_pointer, native),
        'read the counters',
      );
      return native.ref.toDart();
    } finally {
      calloc.free(native);
    }
  }

  /// The notifications of this stream.
  @override
  Stream<AudIoNotification> get notifications =>
      session.notifications.where((n) => n.streamId == id);

  // ...........................................................................
  /// Starts the callbacks; from [AudIoState.failed] it reopens first, during
  /// an interruption it starts when the interruption ends.
  @override
  void start() {
    _checkOpen();
    AudIoException.check(
      bindings.aud_io_stream_start(_pointer),
      'start the stream',
    );
  }

  /// Stops the callbacks; returns when no callback runs.
  @override
  void stop() {
    _checkOpen();
    AudIoException.check(
      bindings.aud_io_stream_stop(_pointer),
      'stop the stream',
    );
  }

  /// Tells the stream that the render function is prepared for the format
  /// of [generation]; it renders again from the next block.
  @override
  void acknowledge(int generation) {
    _checkOpen();
    AudIoException.check(
      bindings.aud_io_stream_acknowledge(_pointer, generation),
      'acknowledge generation $generation',
    );
  }

  /// Changes the devices while the stream plays; null is the default device,
  /// which the stream then follows. The stream keeps its clock, which jumps
  /// by the gap, and reports [AudIoNotificationType.recovered] or
  /// [AudIoNotificationType.formatChanged] as after a loss, also when the
  /// devices are the ones it has. Of several calls in a row the last holds.
  ///
  /// Throws an [AudIoException] for a device that is not there - on iOS for
  /// any output but the current one, which the system routes - and for one of
  /// a direction the stream lacks; the stream plays on then.
  @override
  void setDevices({String? output, String? input}) {
    _checkOpen();
    // Where Dart lists the devices the native side cannot look (Android).
    final listed = session.platform.devices();
    if (listed != null) {
      for (final id in [?output, ?input]) {
        if (!listed.any((device) => device.id == id)) {
          throw AudIoException(
            bindings.AUD_IO_ERROR_NO_DEVICE,
            'There is no device $id.',
          );
        }
      }
    }
    // What the chosen device can take of the maps may be another part; it
    // goes with the device, so that this opens once and for its channels.
    AudChannelMap? takenBy(_Side side, String? id) =>
        listed == null ? null : _reachable(side, deviceId: id);
    final outputMap = takenBy(_output, output);
    final inputMap = takenBy(_input, input);
    using((arena) {
      Pointer<Char> native(String? id) =>
          id == null ? nullptr : id.toNativeUtf8(allocator: arena).cast();
      AudIoException.check(
        bindings.aud_io_stream_set_devices(
          _pointer,
          native(output),
          native(input),
          outputMap?.toNative(arena) ?? nullptr,
          outputMap?.routes.length ?? 0,
          inputMap?.toNative(arena) ?? nullptr,
          inputMap?.routes.length ?? 0,
        ),
        'choose the devices',
      );
    });
    _output.deviceId = output;
    _input.deviceId = input;
  }

  /// Replaces the device channels of the output buses. While the stream
  /// plays it fades to the new map over 5 ms; of several calls in a row the
  /// last holds.
  ///
  /// Throws an [AudIoException] for a stream without
  /// `AudIoStreamConfig.outputBuses`, and for a map with a channel its bus
  /// does not have, with a route that is there twice or with more than
  /// [AudChannelMap.maxRoutes]; the old map stays then.
  @override
  void setOutputMap(AudChannelMap map) => _setMap(_output, map);

  /// Replaces the device channels of the input buses, as [setOutputMap] does
  /// for the output. An input channel records one device channel: a map that
  /// gives it two is refused.
  @override
  void setInputMap(AudChannelMap map) => _setMap(_input, map);

  /// Zeroes the counters.
  @override
  void resetCounters() {
    _checkOpen();
    AudIoException.check(
      bindings.aud_io_stream_reset_counters(_pointer),
      'reset the counters',
    );
  }

  /// Stops and closes the stream; no callback runs afterwards. Can be
  /// called twice.
  @override
  void close() {
    if (isClosed) return;
    bindings.aud_io_stream_close(_pointer);
    _pointer = nullptr;
    session.release(this);
  }

  // ...........................................................................
  /// Runs one callback of a null device with the manual clock: [frames]
  /// frames at [hostTimeNs] with the interleaved [input], or the loop of
  /// the null device without one; returns the interleaved output, both with
  /// the channels of the device.
  @override
  Float32List debugProcess({
    required int frames,
    required int hostTimeNs,
    Float32List? input,
  }) {
    _checkOpen();
    final channels = format.deviceOutputChannels;
    final output = calloc<Float>(frames * channels + 1);
    final nativeInput = input == null
        ? nullptr
        : calloc<Float>(input.length + 1);
    try {
      if (input != null) nativeInput.asTypedList(input.length).setAll(0, input);
      AudIoException.check(
        bindings.aud_io_null_process(
          _pointer,
          nativeInput,
          channels == 0 ? nullptr : output,
          frames,
          hostTimeNs,
        ),
        'run a callback',
      );
      return Float32List.fromList(output.asTypedList(frames * channels));
    } finally {
      calloc.free(output);
      if (nativeInput != nullptr) calloc.free(nativeInput);
    }
  }

  // ...........................................................................
  late Pointer<bindings.AudIoStream> _pointer;
  final _Side _output;
  final _Side _input;

  void _setMap(_Side side, AudChannelMap map) {
    _checkOpen();
    final native = _reachable(side, map: map, deviceId: side.deviceId);
    using((arena) {
      AudIoException.check(
        bindings.aud_io_stream_set_map(
          _pointer,
          side.direction,
          native!.toNative(arena),
          native.routes.length,
        ),
        'set the channel map',
      );
    });
    side.map = map;
  }

  // The routes of [map], or of the map of [side], for the native stream.
  // Where Dart lists the devices (Android) the system folds the channels a
  // device lacks into its first two, and the native side cannot tell: the
  // routes to them stay here, so that they are silent.
  AudChannelMap? _reachable(
    _Side side, {
    required String? deviceId,
    AudChannelMap? map,
  }) {
    final full = map ?? side.map;
    final channels = _listedChannels(side.direction, deviceId);
    if (full == null || channels == null) return full;
    final beyond = full.beyond(channels);
    if (beyond.isEmpty) return full;
    return AudChannelMap([
      for (final route in full.routes)
        if (!beyond.contains(route)) route,
    ]);
  }

  // The channels of the device [id] where Dart lists the devices, at least
  // two; null where it does not or does not know them.
  int? _listedChannels(int direction, String? id) {
    if (id == null) return null;
    final AudIoDevice? device = session.platform
        .devices()
        ?.where((device) => device.id == id)
        .firstOrNull;
    final channels = direction == bindings.AUD_IO_OUTPUT
        ? device?.maxOutputChannels
        : device?.maxInputChannels;
    return channels == null || channels == 0 ? null : math.max(2, channels);
  }

  void _checkOpen() {
    if (isClosed) {
      throw const AudIoException(core.AUD_ERROR_STATE, 'The stream is closed.');
    }
  }
}

// #############################################################################
// One direction of a stream: the device it asked for and the map of its
// buses.
class _Side {
  _Side(this.direction, this.deviceId, List<int>? buses, AudChannelMap? map)
    : map = buses == null ? null : map ?? AudChannelMap.consecutive(buses);

  final int direction;
  String? deviceId;
  AudChannelMap? map;
}
