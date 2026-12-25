// @license
// Copyright (c) Audanika. All Rights Reserved.
//
// Use of this source code is governed by terms that can be
// found in the LICENSE file in the root of this package.

// The native tests of the choice of a device while a stream plays, and of the
// fall-back when the chosen one goes, on the null backend.

#include <atomic>
#include <chrono>
#include <cstring>
#include <string>
#include <thread>
#include <vector>

#include "aud_audio_io.h"
#include "aud_clock.h"
#include "aud_test.hpp"

namespace {

void sleepMs(int ms) {
  std::this_thread::sleep_for(std::chrono::milliseconds(ms));
}

template <typename Done>
bool waitUntil(Done done, int ms = 3000) {
  const int64_t deadline = aud_clock_now_ns() + int64_t{ms} * 1'000'000;
  while (!done()) {
    if (aud_clock_now_ns() > deadline) return false;
    sleepMs(1);
  }
  return true;
}

// Notes that a block was rendered, how wide it was and where its clock stood.
struct Meter {
  std::atomic<int64_t> blocks{0};
  std::atomic<int64_t> position{0};
  std::atomic<bool> backwards{false};
};

int32_t meterRender(void* user, const AudRenderRequest* request) {
  Meter& meter = *static_cast<Meter*>(user);
  const int64_t position = request->time->sample_position;
  if (position < meter.position.load(std::memory_order_relaxed)) {
    meter.backwards.store(true, std::memory_order_relaxed);
  }
  meter.position.store(position + request->frames, std::memory_order_relaxed);
  meter.blocks.fetch_add(1, std::memory_order_relaxed);
  return aud_io_sine_render(nullptr, request);
}

struct Rig {
  explicit Rig(uint32_t direction, uint32_t flags = 0) {
    AudIoSessionConfig config{};
    config.struct_size = sizeof(AudIoSessionConfig);
    config.backend = AUD_IO_BACKEND_NULL;
    config.directions = AUD_IO_DUPLEX;
    config.flags = flags;
    session = aud_io_session_create(&config);
    AudIoStreamConfig stream_config{};
    stream_config.struct_size = sizeof(AudIoStreamConfig);
    stream_config.direction = direction;
    stream_config.render = meterRender;
    stream_config.render_user = &meter;
    int32_t result = AUD_ERROR_FAILED;
    stream = aud_io_stream_open(session, &stream_config, &result);
    AUD_CHECK(stream != nullptr && result == AUD_OK);
  }

  ~Rig() { aud_io_session_destroy(session); }

  void plug(int64_t channels) {
    AUD_CHECK(aud_io_null_inject(session, AUD_IO_FAULT_HOT_PLUG, channels) ==
              AUD_OK);
  }

  AudIoStreamFormat format() {
    AudIoStreamFormat format{};
    format.struct_size = sizeof(AudIoStreamFormat);
    AUD_CHECK(aud_io_stream_format(stream, &format) == AUD_OK);
    return format;
  }

  // Counts the notifications of `type` seen so far.
  int count(uint32_t type) {
    AudIoNotification batch[16];
    int32_t taken = 0;
    do {
      taken = aud_io_session_take_notifications(session, batch, 16);
      for (int32_t i = 0; i < taken; ++i) seen.push_back(batch[i]);
    } while (taken == 16);
    int n = 0;
    for (const AudIoNotification& notification : seen) {
      if (notification.type == type) n += 1;
    }
    return n;
  }

  bool waitCount(uint32_t type, int n) {
    return waitUntil([&] { return count(type) >= n; });
  }

  bool waitRunning() {
    return waitUntil(
        [&] { return aud_io_stream_state(stream) == AUD_IO_STATE_RUNNING; });
  }

  // Waits until a block was rendered after now.
  bool renders() {
    const int64_t before = meter.blocks.load();
    return waitUntil([&] { return meter.blocks.load() > before; });
  }

  Meter meter;
  AudIoSession* session = nullptr;
  AudIoStream* stream = nullptr;
  std::vector<AudIoNotification> seen;
};

bool is(const char* id, const char* expected) {
  return std::strcmp(id, expected) == 0;
}

}  // namespace

// A device of eight channels is chosen while a tone plays: the format stays,
// the clock goes on, no loss is reported.
AUD_TEST(choice_a_device_is_chosen_while_the_stream_plays) {
  Rig rig(AUD_IO_OUTPUT);
  AUD_CHECK(aud_io_stream_start(rig.stream) == AUD_OK);
  AUD_CHECK(rig.renders());
  rig.plug(8);
  AUD_CHECK(aud_io_stream_set_devices(rig.stream, "null:usb:1", nullptr, nullptr, 0, nullptr, 0) ==
            AUD_OK);
  AUD_CHECK(rig.waitCount(AUD_IO_NOTIFY_RECOVERED, 1));
  AUD_CHECK(rig.waitRunning());
  AUD_CHECK(rig.renders());
  AudIoStreamFormat format = rig.format();
  AUD_CHECK(is(format.output_device_id, "null:usb:1"));
  AUD_CHECK(format.output_channels == 2);
  AUD_CHECK(format.device_output_channels == 8);
  AUD_CHECK(format.generation == 1);
  AUD_CHECK(format.fell_back == 0);
  AUD_CHECK(rig.count(AUD_IO_NOTIFY_DISCONNECTED) == 0);
  AUD_CHECK(rig.count(AUD_IO_NOTIFY_FORMAT_CHANGED) == 0);
  // And back to the default device.
  AUD_CHECK(aud_io_stream_set_devices(rig.stream, "", "", nullptr, 0, nullptr, 0) == AUD_OK);
  AUD_CHECK(rig.waitCount(AUD_IO_NOTIFY_RECOVERED, 2));
  format = rig.format();
  AUD_CHECK(is(format.output_device_id, "null:out"));
  AUD_CHECK(format.device_output_channels == 2);
  AUD_CHECK(rig.renders());
  AUD_CHECK(!rig.meter.backwards.load());
}

// The chosen output goes: the output falls back, the input stays where it is.
// The device comes back under a new stream only when it is chosen again.
AUD_TEST(choice_only_the_direction_that_lost_its_device_falls_back) {
  Rig rig(AUD_IO_DUPLEX);
  rig.plug(2);  // null:usb:1, the input
  rig.plug(8);  // null:usb:2, the output
  AUD_CHECK(aud_io_stream_start(rig.stream) == AUD_OK);
  AUD_CHECK(aud_io_stream_set_devices(rig.stream, "null:usb:2",
                                      "null:usb:1", nullptr, 0, nullptr, 0) == AUD_OK);
  AUD_CHECK(rig.waitCount(AUD_IO_NOTIFY_RECOVERED, 1));
  AUD_CHECK(is(rig.format().input_device_id, "null:usb:1"));
  rig.plug(0);
  AUD_CHECK(rig.waitCount(AUD_IO_NOTIFY_DISCONNECTED, 1));
  AUD_CHECK(rig.waitCount(AUD_IO_NOTIFY_RECOVERED, 2));
  AudIoStreamFormat format = rig.format();
  AUD_CHECK(is(format.output_device_id, "null:out"));
  AUD_CHECK(is(format.input_device_id, "null:usb:1"));
  AUD_CHECK(format.fell_back == AUD_IO_OUTPUT);
  AUD_CHECK(rig.renders());
  // Another device arrives: nobody takes it by itself.
  rig.plug(8);
  sleepMs(30);
  AUD_CHECK(rig.count(AUD_IO_NOTIFY_RECOVERED) == 2);
  AUD_CHECK(is(rig.format().output_device_id, "null:out"));
  AUD_CHECK(aud_io_stream_set_devices(rig.stream, "null:usb:3",
                                      "null:usb:1", nullptr, 0, nullptr, 0) == AUD_OK);
  AUD_CHECK(rig.waitCount(AUD_IO_NOTIFY_RECOVERED, 3));
  format = rig.format();
  AUD_CHECK(is(format.output_device_id, "null:usb:3"));
  AUD_CHECK(format.fell_back == 0);
}

// Both directions on one device lose it together.
AUD_TEST(choice_both_directions_of_one_device_fall_back) {
  Rig rig(AUD_IO_DUPLEX);
  rig.plug(4);
  AUD_CHECK(aud_io_stream_start(rig.stream) == AUD_OK);
  AUD_CHECK(aud_io_stream_set_devices(rig.stream, "null:usb:1",
                                      "null:usb:1", nullptr, 0, nullptr, 0) == AUD_OK);
  AUD_CHECK(rig.waitCount(AUD_IO_NOTIFY_RECOVERED, 1));
  rig.plug(0);
  AUD_CHECK(rig.waitCount(AUD_IO_NOTIFY_RECOVERED, 2));
  AUD_CHECK(rig.format().fell_back == AUD_IO_DUPLEX);
  AUD_CHECK(is(rig.format().output_device_id, "null:out"));
  AUD_CHECK(is(rig.format().input_device_id, "null:in"));
}

// A device that is away for a moment but still listed is waited for.
AUD_TEST(choice_a_short_outage_keeps_the_chosen_device) {
  Rig rig(AUD_IO_OUTPUT);
  rig.plug(8);
  AUD_CHECK(aud_io_stream_start(rig.stream) == AUD_OK);
  AUD_CHECK(aud_io_stream_set_devices(rig.stream, "null:usb:1", nullptr, nullptr, 0, nullptr, 0) ==
            AUD_OK);
  AUD_CHECK(rig.waitCount(AUD_IO_NOTIFY_RECOVERED, 1));
  AUD_CHECK(aud_io_null_inject(rig.session, AUD_IO_FAULT_DISCONNECT, 60) ==
            AUD_OK);
  AUD_CHECK(rig.waitCount(AUD_IO_NOTIFY_RECOVERED, 2));
  AUD_CHECK(is(rig.format().output_device_id, "null:usb:1"));
  AUD_CHECK(rig.format().fell_back == 0);
}

// What cannot be chosen is refused, and the stream plays on untouched.
AUD_TEST(choice_an_unknown_device_is_refused_before_anything_closes) {
  Rig rig(AUD_IO_OUTPUT);
  rig.plug(8);
  AUD_CHECK(aud_io_stream_start(rig.stream) == AUD_OK);
  AUD_CHECK(aud_io_stream_set_devices(rig.stream, "nowhere", nullptr, nullptr, 0, nullptr, 0) ==
            AUD_IO_ERROR_NO_DEVICE);
  // An input is no output.
  AUD_CHECK(aud_io_stream_set_devices(rig.stream, "null:in", nullptr, nullptr, 0, nullptr, 0) ==
            AUD_IO_ERROR_NO_DEVICE);
  AUD_CHECK(aud_io_stream_set_devices(rig.stream, nullptr, "null:usb:1", nullptr, 0, nullptr, 0) ==
            AUD_ERROR_INVALID_ARGUMENT);
  AUD_CHECK(aud_io_stream_set_devices(nullptr, nullptr, nullptr, nullptr, 0, nullptr, 0) ==
            AUD_ERROR_INVALID_ARGUMENT);
  sleepMs(20);
  AUD_CHECK(rig.count(AUD_IO_NOTIFY_RECOVERED) == 0);
  AUD_CHECK(aud_io_stream_state(rig.stream) == AUD_IO_STATE_RUNNING);
}

// Ten choices in a row end on the last one.
AUD_TEST(choice_ten_in_a_row_end_on_the_last) {
  Rig rig(AUD_IO_OUTPUT);
  rig.plug(4);
  rig.plug(8);
  AUD_CHECK(aud_io_stream_start(rig.stream) == AUD_OK);
  for (int i = 0; i < 10; ++i) {
    AUD_CHECK(aud_io_stream_set_devices(
                  rig.stream, i % 2 == 0 ? "null:usb:1" : "null:usb:2",
                  nullptr, nullptr, 0, nullptr, 0) == AUD_OK);
    if (i % 3 == 0) sleepMs(2);
  }
  AUD_CHECK(waitUntil([&] {
    return is(rig.format().output_device_id, "null:usb:2") &&
           aud_io_stream_state(rig.stream) == AUD_IO_STATE_RUNNING;
  }));
  sleepMs(30);
  AUD_CHECK(is(rig.format().output_device_id, "null:usb:2"));
  AUD_CHECK(rig.renders());
  AUD_CHECK(!rig.meter.backwards.load());
}

// A stopped stream changes its device and stays stopped.
AUD_TEST(choice_a_stopped_stream_stays_stopped) {
  Rig rig(AUD_IO_OUTPUT);
  rig.plug(8);
  AUD_CHECK(aud_io_stream_set_devices(rig.stream, "null:usb:1", nullptr, nullptr, 0, nullptr, 0) ==
            AUD_OK);
  AUD_CHECK(rig.waitCount(AUD_IO_NOTIFY_RECOVERED, 1));
  AUD_CHECK(aud_io_stream_state(rig.stream) == AUD_IO_STATE_STOPPED);
  AUD_CHECK(is(rig.format().output_device_id, "null:usb:1"));
  AUD_CHECK(rig.meter.blocks.load() == 0);
  AUD_CHECK(aud_io_stream_start(rig.stream) == AUD_OK);
  AUD_CHECK(rig.renders());
}

// A choice during an interruption holds once the audio is back.
AUD_TEST(choice_during_an_interruption_waits_for_its_end) {
  Rig rig(AUD_IO_OUTPUT);
  rig.plug(8);
  AUD_CHECK(aud_io_stream_start(rig.stream) == AUD_OK);
  AUD_CHECK(aud_io_null_inject(rig.session, AUD_IO_FAULT_INTERRUPT, 1) ==
            AUD_OK);
  AUD_CHECK(rig.waitCount(AUD_IO_NOTIFY_INTERRUPTED, 1));
  AUD_CHECK(aud_io_stream_set_devices(rig.stream, "null:usb:1", nullptr, nullptr, 0, nullptr, 0) ==
            AUD_OK);
  sleepMs(20);
  AUD_CHECK(aud_io_stream_state(rig.stream) == AUD_IO_STATE_INTERRUPTED);
  AUD_CHECK(aud_io_null_inject(rig.session, AUD_IO_FAULT_INTERRUPT, 0) ==
            AUD_OK);
  AUD_CHECK(rig.waitCount(AUD_IO_NOTIFY_RESUMED, 1));
  AUD_CHECK(rig.waitRunning());
  AUD_CHECK(is(rig.format().output_device_id, "null:usb:1"));
  AUD_CHECK(rig.renders());
}

// A stream that does not run while the system holds the audio hears that its
// choice waits, and opens at the end of the interruption, still stopped.
AUD_TEST(choice_of_a_stopped_stream_during_an_interruption) {
  Rig rig(AUD_IO_OUTPUT);
  rig.plug(8);
  AUD_CHECK(aud_io_null_inject(rig.session, AUD_IO_FAULT_INTERRUPT, 1) ==
            AUD_OK);
  AUD_CHECK(rig.waitCount(AUD_IO_NOTIFY_INTERRUPTED, 1));
  AUD_CHECK(aud_io_stream_set_devices(rig.stream, "null:usb:1", nullptr,
                                      nullptr, 0, nullptr, 0) == AUD_OK);
  AUD_CHECK(rig.waitCount(AUD_IO_NOTIFY_INTERRUPTED, 2));
  AUD_CHECK(rig.count(AUD_IO_NOTIFY_RECOVERED) == 0);
  AUD_CHECK(aud_io_null_inject(rig.session, AUD_IO_FAULT_INTERRUPT, 0) ==
            AUD_OK);
  AUD_CHECK(rig.waitCount(AUD_IO_NOTIFY_RESUMED, 1));
  AUD_CHECK(rig.count(AUD_IO_NOTIFY_RECOVERED) == 1);
  AUD_CHECK(aud_io_stream_state(rig.stream) == AUD_IO_STATE_STOPPED);
  AUD_CHECK(is(rig.format().output_device_id, "null:usb:1"));
  AUD_CHECK(rig.meter.blocks.load() == 0);
  AUD_CHECK(aud_io_stream_start(rig.stream) == AUD_OK);
  AUD_CHECK(rig.renders());
}
