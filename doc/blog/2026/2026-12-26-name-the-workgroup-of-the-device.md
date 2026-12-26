<!--
@license
Copyright (c) Audanika. All Rights Reserved.

Use of this source code is governed by terms that can be
found in the LICENSE file in the root of this package.
-->

# Name the workgroup of the device

## Motivation

- A renderer may spread a block over threads of its own. The system runs them by
  the deadline of the device only if they join the workgroup of its audio thread.
- On a Mac anybody can read the workgroup of a device. On iPhone and iPad only the
  output unit knows it, and that one lives inside this package.

## Strategy

- Hand the workgroup out per stream, on iOS and macOS alike.
- Give none where there is none: other platforms, the null device, a stream without
  a device.

## Implementation

- `aud_io_stream_workgroup` reads it from the device on macOS and from the output
  unit on iOS, the input one for a stream without an output. The caller gives it
  back with `aud_io_workgroup_release`.
- `AudIoStreamFfi.withWorkgroup` does both around a function, so nothing is left to
  release in Dart.
- A new device has another workgroup, also when the format stays and the stream
  only reports `recovered`. An app reads it again after every `started`, which
  follows in either case, and after `routeChanged`.
- The version of the API is 6.

## Result

- The null device has none; the devices of a Mac and of the iOS simulator name one,
  proven by the integration test.

## Open Points

- What it brings on a device was measured before with a copy of this package: a
  block with four threads took 65 instead of 97 µs on an iPad.
