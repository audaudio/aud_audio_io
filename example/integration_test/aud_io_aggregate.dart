// @license
// Copyright (c) Audanika. All Rights Reserved.
//
// Use of this source code is governed by terms that can be
// found in the LICENSE file in the root of this package.

import 'dart:convert';
import 'dart:ffi';

import 'package:ffi/ffi.dart';

// The functions of Core Foundation and of the HAL that make an aggregate
// device; the macOS backend links both.
typedef _Ref = Pointer<Void>;

final DynamicLibrary _process = DynamicLibrary.process();

final _createString = _process
    .lookupFunction<
      _Ref Function(_Ref, Pointer<Utf8>, Uint32),
      _Ref Function(_Ref, Pointer<Utf8>, int)
    >('CFStringCreateWithCString');

final _createNumber = _process
    .lookupFunction<
      _Ref Function(_Ref, Long, Pointer<Int32>),
      _Ref Function(_Ref, int, Pointer<Int32>)
    >('CFNumberCreate');

final _createDictionary = _process
    .lookupFunction<
      _Ref Function(_Ref, Long, _Ref, _Ref),
      _Ref Function(_Ref, int, _Ref, _Ref)
    >('CFDictionaryCreateMutable');

final _setValue = _process
    .lookupFunction<
      Void Function(_Ref, _Ref, _Ref),
      void Function(_Ref, _Ref, _Ref)
    >('CFDictionarySetValue');

final _createArray = _process
    .lookupFunction<
      _Ref Function(_Ref, Long, _Ref),
      _Ref Function(_Ref, int, _Ref)
    >('CFArrayCreateMutable');

final _append = _process
    .lookupFunction<Void Function(_Ref, _Ref), void Function(_Ref, _Ref)>(
      'CFArrayAppendValue',
    );

final _release = _process
    .lookupFunction<Void Function(_Ref), void Function(_Ref)>('CFRelease');

final _create = _process
    .lookupFunction<
      Int32 Function(_Ref, Pointer<Uint32>),
      int Function(_Ref, Pointer<Uint32>)
    >('AudioHardwareCreateAggregateDevice');

final _destroy = _process
    .lookupFunction<Int32 Function(Uint32), int Function(int)>(
      'AudioHardwareDestroyAggregateDevice',
    );

final _read = _process
    .lookupFunction<
      Int32 Function(
        Uint32,
        Pointer<Uint32>,
        Uint32,
        _Ref,
        Pointer<Uint32>,
        _Ref,
      ),
      int Function(int, Pointer<Uint32>, int, _Ref, Pointer<Uint32>, _Ref)
    >('AudioObjectGetPropertyData');

// The property [selector] of the HAL object [id] in the global scope, into
// [size] bytes at [out]; [qualifier] is what a translation starts from.
void _property(
  Arena arena,
  int id,
  String selector,
  _Ref out,
  int size, {
  Pointer<_Ref>? qualifier,
}) {
  int code(String text) =>
      ascii.encode(text).fold(0, (value, byte) => value << 8 | byte);
  final address = arena<Uint32>(3)
    ..[0] = code(selector)
    ..[1] = code('glob')
    ..[2] = 0;
  final result = _read(
    id,
    address,
    qualifier == null ? 0 : sizeOf<_Ref>(),
    qualifier?.cast() ?? nullptr,
    arena<Uint32>()..value = size,
    out,
  );
  if (result != 0) throw StateError('The HAL refuses $selector: $result');
}

/// The rate the HAL itself reports for the device with the id [uid].
double halSampleRateOf(String uid) => using((arena) {
  final string = _createString(
    nullptr,
    uid.toNativeUtf8(allocator: arena),
    AudIoAggregate._utf8,
  );
  try {
    final id = arena<Uint32>();
    // 1 is the system object, 'uidd' translates an id to its device.
    _property(
      arena,
      1,
      'uidd',
      id.cast(),
      4,
      qualifier: arena<_Ref>()..value = string,
    );
    final rate = arena<Double>();
    _property(arena, id.value, 'nsrt', rate.cast(), 8);
    return rate.value;
  } finally {
    _release(string);
  }
});

// #############################################################################
/// A private aggregate device of macOS: several devices as one, whose
/// channels follow one another. Only the process that makes it sees it, and
/// it goes with the process.
class AudIoAggregate {
  AudIoAggregate._(this.uid, this._id);

  /// Makes one of the devices with the ids [devices]; the first gives the
  /// clock, the others are resampled to it. Throws a [StateError] with the
  /// error of the HAL.
  factory AudIoAggregate.of(List<String> devices) {
    const uid = 'com.audanika.aud-audio-io.test-aggregate';
    return using((arena) {
      final owned = <_Ref>[];
      _Ref own(_Ref ref) {
        owned.add(ref);
        return ref;
      }

      _Ref string(String value) => own(
        _createString(nullptr, value.toNativeUtf8(allocator: arena), _utf8),
      );
      _Ref number(int value) =>
          own(_createNumber(nullptr, _sInt32, arena<Int32>()..value = value));
      _Ref dictionary(Map<String, _Ref> values) {
        final result = own(
          _createDictionary(
            nullptr,
            0,
            _process.lookup('kCFTypeDictionaryKeyCallBacks'),
            _process.lookup('kCFTypeDictionaryValueCallBacks'),
          ),
        );
        for (final MapEntry(:key, :value) in values.entries) {
          _setValue(result, string(key), value);
        }
        return result;
      }

      final list = own(
        _createArray(nullptr, 0, _process.lookup('kCFTypeArrayCallBacks')),
      );
      for (final device in devices) {
        _append(
          list,
          dictionary({
            'uid': string(device),
            if (device != devices.first) 'drift': number(1),
          }),
        );
      }
      final id = arena<Uint32>();
      final result = _create(
        dictionary({
          'uid': string(uid),
          'name': string('aud_audio_io test aggregate'),
          'private': number(1),
          'master': string(devices.first),
          'subdevices': list,
        }),
        id,
      );
      owned.reversed.forEach(_release);
      if (result != 0) throw StateError('The HAL refuses: $result');
      return AudIoAggregate._(uid, id.value);
    });
  }

  // kCFStringEncodingUTF8 and kCFNumberSInt32Type.
  static const int _utf8 = 0x08000100;
  static const int _sInt32 = 3;

  /// The id of the device in the list of a session.
  final String uid;

  final int _id;
  bool _disposed = false;

  /// Removes the device.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _destroy(_id);
  }
}
