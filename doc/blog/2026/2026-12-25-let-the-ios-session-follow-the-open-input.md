<!--
@license
Copyright (c) Audanika. All Rights Reserved.

Use of this source code is governed by terms that can be
found in the LICENSE file in the root of this package.
-->

# Let the iOS session follow the open input

## Motivation

- On iOS the session took the category for playing and recording with the first
  input that opened, and kept it until the session was disposed. An app that had
  recorded once went on playing in that mode, at another level and route.
- A stream always started its clock at 0. A stream that takes the place of
  another could not go on with the time of the first.

## Strategy

- Derive the category and the mode from the streams that are open, each time one
  opens or closes, instead of remembering that there once was an input.
- Hand the first sample position to the stream when it is opened.

## The session

- While a stream has an input, the category is play and record, with the
  measurement mode when a stream asks for it. Once the last input closed, it is
  playback again.
- The decision is a function without any iOS in it, so a native test holds it
  as a table; only the call that sets the category needs a device.
- The backend is told after a stream was closed for good and after an open that
  failed. A stream that reopens its device in a recovery does not flap between
  the categories.

## The clock

- `AudIoStreamConfig.startPosition` is the sample position of the first block.
  A gap later on counts from there.
- The config struct grew by one field; the C API is version 4. Callers built
  against version 3 pass the shorter struct and start at 0.

## Proof

- 71 native tests on the null device under the address, the undefined
  behaviour, the realtime and the thread sanitizer; 82 tests in Dart.
- The example builds for iOS without signing.

## Open Points

- What iOS makes of the category is proven on a device only: a tone has to be as
  loud behind the last input as before the first.
