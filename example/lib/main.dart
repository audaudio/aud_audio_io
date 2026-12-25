// @license
// Copyright (c) Audanika. All Rights Reserved.
//
// Use of this source code is governed by terms that can be
// found in the LICENSE file in the root of this package.

import 'dart:async';
import 'dart:convert';

import 'package:aud_audio_io/aud_audio_io_ffi.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

void main() {
  runApp(const AudIoExampleApp());
}

// #############################################################################
/// What the example renders.
enum AudIoExampleMode {
  /// A sine on one channel of the output, or on all of them.
  sine('Sine', AudIoDirection.output),

  /// The input on the output.
  monitor('Monitor', AudIoDirection.duplex),

  /// Clicks on the output, found again at the input.
  probe('Latency probe', AudIoDirection.duplex);

  const AudIoExampleMode(this.label, this.direction);

  /// The name on the button.
  final String label;

  /// The direction of the stream.
  final AudIoDirection direction;
}

// #############################################################################
/// Shows the devices, plays a stream in one of [AudIoExampleMode] and shows
/// its format, counters, timing and notifications: the app the numbers on
/// the reference devices are measured with (ticket 21).
class AudIoExampleApp extends StatefulWidget {
  /// Creates the example app.
  const AudIoExampleApp({super.key, this.backend = AudIoBackend.platform});

  /// Where the streams play; the test takes the null device.
  final AudIoBackend backend;

  @override
  State<AudIoExampleApp> createState() => _AudIoExampleAppState();
}

class _AudIoExampleAppState extends State<AudIoExampleApp> {
  late final AudIoSessionFfi _session;
  late final StreamSubscription<AudIoNotification> _subscription;
  List<AudIoDevice> _devices = const [];
  AudIoPermission? _permission;
  AudIoExampleMode _mode = AudIoExampleMode.sine;
  String? _outputId;
  String? _inputId;
  int? _channel;
  AudIoStream? _stream;
  AudIoProbe? _probe;
  AudIoStreamFormat? _format;
  AudIoCounters? _counters;
  AudIoProbeResult? _probeResult;
  Timer? _timer;
  String? _error;
  final List<String> _log = [];

  @override
  void initState() {
    super.initState();
    _session = AudIoSessionFfi(
      backend: widget.backend,
      directions: AudIoDirection.duplex,
    );
    _subscription = _session.notifications.listen(_onNotification);
    _refresh();
  }

  @override
  void dispose() {
    _timer?.cancel();
    unawaited(_subscription.cancel());
    _session.dispose();
    _probe?.dispose();
    super.dispose();
  }

  void _refresh() {
    try {
      _devices = _session.devices;
      _permission = _session.permission;
      // A device that went is no choice any more.
      if (!_devices.any((d) => d.id == _outputId)) _outputId = null;
      if (!_devices.any((d) => d.id == _inputId)) _inputId = null;
    } on AudIoException catch (e) {
      _error = e.message;
    }
  }

  void _onNotification(AudIoNotification notification) {
    final stream = _stream;
    if (notification.type == AudIoNotificationType.devicesChanged) _refresh();
    setState(() {
      _format = stream == null || stream.isClosed ? null : stream.format;
      _log.insert(
        0,
        '${notification.type.name} ${notification.reason.name}'
        '${notification.value > 0 ? ' ${notification.elapsed.inMilliseconds} ms' : ''}',
      );
      if (_log.length > 30) _log.removeLast();
    });
  }

  Future<void> _askPermission() async {
    final answer = await _session.requestPermission();
    setState(() => _permission = answer);
  }

  /// The channels of the output the sine can play on.
  int get _channels =>
      _devices
          .where(
            (d) => _outputId == null ? d.isDefaultOutput : d.id == _outputId,
          )
          .firstOrNull
          ?.maxOutputChannels
          .clamp(1, AudChannelMap.maxDeviceChannels) ??
      2;

  /// The one channel of the sine on [_channel], or on every channel.
  AudChannelMap get _sineMap => AudChannelMap([
    for (var c = 0; c < _channels; c++)
      if (_channel == null || _channel == c)
        AudChannelRoute(bus: 0, busChannel: 0, deviceChannel: c),
  ]);

  void _choose({String? output, String? input, int? channel}) {
    final moves = output != _outputId || input != _inputId;
    setState(() {
      _error = null;
      _outputId = output;
      _inputId = input;
      _channel = channel != null && channel < _channels ? channel : null;
    });
    final stream = _stream;
    if (stream == null) return;
    try {
      if (_mode == AudIoExampleMode.sine) stream.setOutputMap(_sineMap);
      if (moves) {
        stream.setDevices(
          output: output,
          input: _mode.direction.hasInput ? input : null,
        );
      }
    } on AudIoException catch (e) {
      setState(() => _error = e.message);
    }
  }

  void _start() {
    setState(() => _error = null);
    try {
      final probe = _mode == AudIoExampleMode.probe
          ? AudIoProbe(intervalFrames: 24000)
          : null;
      final stream = _session.open(
        // The render functions of the package follow a new format.
        AudIoStreamConfig(
          direction: _mode.direction,
          followFormat: true,
          outputDeviceId: _session.choosesOutput ? _outputId : null,
          inputDeviceId: _mode.direction.hasInput ? _inputId : null,
          outputBuses: _mode == AudIoExampleMode.sine ? const [1] : null,
          outputMap: _mode == AudIoExampleMode.sine ? _sineMap : null,
        ),
        render: switch (_mode) {
          AudIoExampleMode.sine => AudIoStreamFfi.sineRender,
          AudIoExampleMode.monitor => AudIoStreamFfi.thruRender,
          AudIoExampleMode.probe => AudIoProbe.render,
        },
        user: probe?.pointer,
      );
      stream.start();
      _probe = probe;
      _stream = stream;
      _format = stream.format;
      _timer = Timer.periodic(const Duration(milliseconds: 250), (_) {
        if (stream.isClosed) return;
        setState(() {
          _counters = stream.counters;
          _probeResult = _probe?.read();
        });
      });
    } on AudIoException catch (e) {
      setState(() => _error = e.message);
    }
  }

  void _stop() {
    _timer?.cancel();
    _stream?.close();
    _probe?.dispose();
    setState(() {
      _stream = null;
      _probe = null;
    });
  }

  Map<String, Object?> _report() {
    final format = _format;
    final counters = _counters;
    final probe = _probeResult;
    double ms(int ns) => ns / 1e6;
    return {
      'mode': _mode.name,
      if (format != null)
        'format': {
          'backend': format.backend,
          'sampleRate': format.sampleRate,
          'outputChannels': format.outputChannels,
          'inputChannels': format.inputChannels,
          'bufferFrames': format.bufferFrames,
          'burstFrames': format.burstFrames,
          'maxFrames': format.maxFrames,
          'exclusive': format.exclusive,
          'timeSource': format.timeSource.name,
        },
      if (counters != null)
        'counters': {
          'callbacks': counters.callbacks,
          'callbackFramesMin': counters.callbackFramesMin,
          'callbackFramesMax': counters.callbackFramesMax,
          'periodMeanMs': ms(counters.periodMeanNs.round()),
          'periodMaxMs': ms(counters.periodMaxNs),
          'lateCallbacks': counters.lateCallbacks,
          'xruns': counters.xruns,
          'disconnects': counters.disconnects,
          'recoveries': counters.recoveries,
          'recoveryLastMs': ms(counters.recoveryTimeLastNs),
          'recoveryMaxMs': ms(counters.recoveryTimeMaxNs),
          'callbackMeanMs': ms(counters.callbackTimeMeanNs.round()),
          'callbackMaxMs': ms(counters.callbackTimeMaxNs),
          'jitterMaxMs': ms(counters.hostTimeJitterMaxNs),
          'accuracyMs': ms(counters.lastTime.hostTimeAccuracyNs),
          'outputLatencyFrames': counters.lastTime.outputLatencyFrames,
          'inputLatencyFrames': counters.lastTime.inputLatencyFrames,
        },
      if (probe != null)
        'probe': {
          'clicks': probe.clicks,
          'detections': probe.detections,
          'roundTripFrames': probe.lastRoundTripFrames,
          'roundTripMinFrames': probe.minRoundTripFrames,
          'roundTripMaxFrames': probe.maxRoundTripFrames,
          'reportedFrames': probe.reportedRoundTripFrames,
          'errorFrames': probe.errorFrames,
          'inputPeak': probe.inputPeak,
        },
    };
  }

  @override
  Widget build(BuildContext context) {
    final running = _stream != null;
    return MaterialApp(
      home: Scaffold(
        appBar: AppBar(title: const Text('aud_audio_io')),
        body: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Text('Backend: ${_session.backendName}'),
            Row(
              children: [
                Text('Microphone: ${_permission?.name ?? '?'}'),
                const SizedBox(width: 8),
                if (_permission != AudIoPermission.granted)
                  TextButton(
                    onPressed: _askPermission,
                    child: const Text('Allow'),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            SegmentedButton<AudIoExampleMode>(
              segments: [
                for (final mode in AudIoExampleMode.values)
                  ButtonSegment(value: mode, label: Text(mode.label)),
              ],
              selected: {_mode},
              onSelectionChanged: running
                  ? null
                  : (selection) => setState(() => _mode = selection.single),
            ),
            const SizedBox(height: 8),
            if (_session.choosesOutput)
              _Choice<String>(
                key: const Key('output'),
                label: 'Output',
                none: 'System default',
                value: _outputId,
                values: {
                  for (final d in _devices)
                    if (d.directions.hasOutput)
                      d.id: '${d.name} (${d.maxOutputChannels})',
                },
                onChanged: (id) =>
                    _choose(output: id, input: _inputId, channel: _channel),
              ),
            if (_mode.direction.hasInput)
              _Choice<String>(
                key: const Key('input'),
                label: 'Input',
                none: 'System default',
                value: _inputId,
                values: {
                  for (final d in _devices)
                    if (d.directions.hasInput)
                      d.id: '${d.name} (${d.maxInputChannels})',
                },
                onChanged: (id) =>
                    _choose(output: _outputId, input: id, channel: _channel),
              ),
            if (_mode == AudIoExampleMode.sine)
              _Choice<int>(
                key: const Key('channel'),
                label: 'Tone on',
                none: 'All channels',
                value: _channel,
                values: {
                  for (var c = 0; c < _channels; c++) c: 'Channel ${c + 1}',
                },
                onChanged: (channel) => _choose(
                  output: _outputId,
                  input: _inputId,
                  channel: channel,
                ),
              ),
            const SizedBox(height: 8),
            Row(
              children: [
                FilledButton(
                  key: const Key('start'),
                  onPressed: running ? _stop : _start,
                  child: Text(running ? 'Stop' : 'Start'),
                ),
                const SizedBox(width: 8),
                OutlinedButton(
                  onPressed: () => Clipboard.setData(
                    ClipboardData(
                      text: const JsonEncoder.withIndent('  ')
                          .convert(_report()),
                    ),
                  ),
                  child: const Text('Copy report'),
                ),
              ],
            ),
            if (_error != null)
              Text(_error!, style: const TextStyle(color: Colors.red)),
            _Section('Format', [
              if (_format case final format?) ...[
                format.toString(),
                'Time source: ${format.timeSource.name}',
                'Devices: out "${format.outputDeviceId}"'
                    '${format.outputFellBack ? ' (fell back)' : ''} '
                    'in "${format.inputDeviceId}"'
                    '${format.inputFellBack ? ' (fell back)' : ''}',
                'Channels of the device: ${format.deviceOutputChannels} out, '
                    '${format.deviceInputChannels} in',
              ],
            ]),
            _Section('Counters', [
              if (_counters case final c?) ...[
                'State: ${c.state.name}',
                'Callbacks: ${c.callbacks} '
                    '(${c.callbackFramesMin}..${c.callbackFramesMax} frames)',
                'Period: ${(c.periodMeanNs / 1e6).toStringAsFixed(2)} ms '
                    'mean, ${(c.periodMaxNs / 1e6).toStringAsFixed(2)} max',
                'Late: ${c.lateCallbacks}, xruns: ${c.xruns}',
                'Disconnects: ${c.disconnects}, recoveries: ${c.recoveries} '
                    '(last ${(c.recoveryTimeLastNs / 1e6).toStringAsFixed(0)} ms)',
                'Interruptions: ${c.interruptions}, held: ${c.heldBlocks}',
                'Callback: ${(c.callbackTimeMeanNs / 1e3).toStringAsFixed(0)} '
                    'µs mean, ${(c.callbackTimeMaxNs / 1e3).toStringAsFixed(0)}'
                    ' µs max',
                'Latency: out ${c.lastTime.outputLatencyFrames}, '
                    'in ${c.lastTime.inputLatencyFrames} frames',
                'Host time: ${c.lastTime.hostTimeSource.name}, accuracy '
                    '${(c.lastTime.hostTimeAccuracyNs / 1e3).toStringAsFixed(0)}'
                    ' µs, jitter max '
                    '${(c.hostTimeJitterMaxNs / 1e3).toStringAsFixed(0)} µs',
              ],
            ]),
            if (_probeResult case final p?)
              _Section('Latency probe', [
                'Clicks: ${p.clicks}, found: ${p.detections}',
                'Round trip: ${p.lastRoundTripFrames} frames '
                    '(${p.minRoundTripFrames}..${p.maxRoundTripFrames})',
                'Reported: ${p.reportedRoundTripFrames} frames, '
                    'error ${p.errorFrames} frames',
                'Input peak: ${p.inputPeak.toStringAsFixed(3)}',
              ]),
            _Section('Devices', [
              for (final d in _devices)
                '${d.isDefaultOutput || d.isDefaultInput ? '* ' : ''}'
                    '${d.name} (${d.route.name}, ${d.maxOutputChannels} out, '
                    '${d.maxInputChannels} in, id ${d.id})',
            ]),
            _Section('Notifications', _log),
          ],
        ),
      ),
    );
  }
}

// One of [values], or none, which stands first.
class _Choice<T extends Object> extends StatelessWidget {
  const _Choice({
    required this.label,
    required this.none,
    required this.value,
    required this.values,
    required this.onChanged,
    super.key,
  });

  final String label;
  final String none;
  final T? value;
  final Map<T, String> values;
  final ValueChanged<T?> onChanged;

  @override
  Widget build(BuildContext context) => InputDecorator(
    decoration: InputDecoration(labelText: label, border: InputBorder.none),
    child: DropdownButton<T?>(
      isExpanded: true,
      value: values.containsKey(value) ? value : null,
      items: [
        DropdownMenuItem<T?>(child: Text(none)),
        for (final MapEntry(:key, :value) in values.entries)
          DropdownMenuItem<T?>(value: key, child: Text(value)),
      ],
      onChanged: onChanged,
    ),
  );
}

class _Section extends StatelessWidget {
  const _Section(this.title, this.lines);

  final String title;
  final List<String> lines;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 16),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title, style: Theme.of(context).textTheme.titleMedium),
        for (final line in lines) Text(line),
      ],
    ),
  );
}
