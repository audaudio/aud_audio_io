<!--
@license
Copyright (c) Audanika. All Rights Reserved.

Use of this source code is governed by terms that can be
found in the LICENSE file in the root of this package.
-->

# Choose devices and map buses to their channels

## Motivation

- A stream opened a device once and stayed on it, and it knew one bus per
  direction. A musician with an interface of eight channels could play on two.
- Worse, a third channel was heard in the first two: miniaudio blends the
  channels when their number differs from that of the device.

## Strategy

- Put every channel at its number first; without that a map means nothing.
- Let the running stream change its devices, so its clock and its client stay.
- Carry the map out on the audio thread, with tables made elsewhere.
- Say what happened - fallen back, channels missing - instead of hiding it.

## Wide devices

- On macOS and Windows a device of more than two channels is opened whole, up to
  32, and the stream counts the channels itself. miniaudio then converts none.
- miniaudio knew the first stream of a macOS device only: of two interfaces in an
  aggregate device it opened one. The vendored copy now takes all streams.
- iOS and Android are asked for the channels a map needs, and for no more than
  two without one: a wider request can cost the low latency path.
- The format reports the channels of the device beside those of the stream.

## The devices of a running stream

```mermaid
sequenceDiagram
  Client->>Stream: setDevices(output, input)
  Stream->>Worker: reopen
  Worker->>Device: close the old one, open the new one
  alt it opens
    Worker-->>Client: recovered, or formatChanged
  else it went
    Worker->>Device: open the default one
    Worker-->>Client: recovered, outputFellBack
  end
```

- Only the direction whose device went falls back. The stream does not return by
  itself; a cable with a loose contact would switch back and forth.
- On iOS the system chooses the output. `choosesOutput` says so beforehand.

## The map

- `AudChannelMap` is a list of routes: a channel of a bus to a channel of the
  device. `consecutive`, `stacked` and `withBus` make the usual ones.
- A new map reaches the audio thread through a lock-free queue and takes over
  with a fade of 5 ms; the old tables come back and are freed elsewhere.
- A route to a channel the device lacks is silent and is kept: it sounds as soon
  as a device has the channel.

## Proof

- 104 native tests under ASan/UBSan, ThreadSanitizer and RealtimeSanitizer, on a
  null device with an interface of eight channels that comes and goes.
- On a MacBook Pro the integration test changed between the speakers and an
  aggregate device within about 70 ms and fell back within about 150 ms when the
  aggregate went, without an xrun.

## Open Points

- No interface of more than two channels was heard yet, on no platform.
- iOS, Android and Windows: the change and the map are untested on devices; the
  Windows code was not compiled on the Mac this was written on.
- An aggregate device of two interfaces: the change in miniaudio ran with a
  channel count claimed on the speakers, not on such a device.
- Two devices with a clock each need an aggregate device of the system.
