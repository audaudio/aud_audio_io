// @license
// Copyright (c) Audanika. All Rights Reserved.
//
// Use of this source code is governed by terms that can be
// found in the LICENSE file in the root of this package.

// The native tests of the channel map: buses reach the device channels their
// routes name and no other, and a map changes while the stream plays without
// a step. On the null backend with the manual clock.

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <thread>
#include <vector>

#include "aud_audio_io.h"
#include "aud_clock.h"
#include "aud_io_channel_map.hpp"
#include "aud_io_internal.hpp"
#include "aud_test.hpp"

namespace {

constexpr double kRate = 48000.0;
constexpr uint32_t kFadeFrames = 240;  // 5 ms

using Routes = std::vector<AudIoChannelRoute>;

// The signal of channel `c` of bus `b` at the sample position `t`: another
// one for every channel, exact in float, never 0.
float signalOf(uint32_t b, uint32_t c, int64_t t) {
  const int64_t step = (t * 7 + b * 31 + c * 13) % 101 + 1;
  return float(step) / 256.0f * ((b + c) % 2 == 0 ? 1.0f : -1.0f);
}

// Writes its signal into every channel of every output bus, or a constant;
// keeps what every channel of every input bus held, one after the other.
struct Buses {
  bool constant = false;
  std::vector<uint32_t> outputs;
  std::vector<uint32_t> inputs;
  std::vector<std::vector<float>> captured;
  uint32_t largest = 0;
};

int32_t busesRender(void* user, const AudRenderRequest* request) {
  Buses& buses = *static_cast<Buses*>(user);
  AUD_TEST_RTSAN_OFF();
  buses.largest = std::max(buses.largest, request->frames);
  buses.outputs.clear();
  buses.inputs.clear();
  for (uint32_t b = 0; b < request->num_output_buses; ++b) {
    const AudAudioBus& bus = request->outputs[b];
    buses.outputs.push_back(bus.num_channels);
    for (uint32_t c = 0; c < bus.num_channels; ++c) {
      for (uint32_t f = 0; f < request->frames; ++f) {
        bus.channels[c][f] =
            buses.constant
                ? 0.5f
                : signalOf(b, c, request->time->sample_position + f);
      }
    }
  }
  size_t plane = 0;
  for (uint32_t b = 0; b < request->num_input_buses; ++b) {
    const AudAudioBus& bus = request->inputs[b];
    buses.inputs.push_back(bus.num_channels);
    for (uint32_t c = 0; c < bus.num_channels; ++c, ++plane) {
      if (buses.captured.size() <= plane) buses.captured.resize(plane + 1);
      buses.captured[plane].insert(buses.captured[plane].end(),
                                   bus.channels[c],
                                   bus.channels[c] + request->frames);
    }
  }
  AUD_TEST_RTSAN_ON();
  return AUD_OK;
}

// A stream with buses and a map on a null device of `device` channels.
struct Rig {
  Rig(uint32_t device, std::vector<uint32_t> output_widths,
      Routes output_routes, std::vector<uint32_t> input_widths = {},
      Routes input_routes = {}) {
    AudIoSessionConfig config{};
    config.struct_size = sizeof(AudIoSessionConfig);
    config.backend = AUD_IO_BACKEND_NULL;
    config.directions = AUD_IO_DUPLEX;
    config.flags = AUD_IO_SESSION_MANUAL_CLOCK;
    session = aud_io_session_create(&config);
    AUD_CHECK(aud_io_null_inject(session, AUD_IO_FAULT_HOT_PLUG, device) ==
              AUD_OK);
    AudIoStreamConfig stream_config{};
    stream_config.struct_size = sizeof(AudIoStreamConfig);
    stream_config.direction = (output_widths.empty() ? 0 : AUD_IO_OUTPUT) |
                              (input_widths.empty() ? 0 : AUD_IO_INPUT);
    if (!output_widths.empty()) stream_config.output_device_id = "null:usb:1";
    if (!input_widths.empty()) stream_config.input_device_id = "null:usb:1";
    stream_config.sample_rate = kRate;
    stream_config.render = busesRender;
    stream_config.render_user = &buses;
    stream_config.num_output_buses = uint32_t(output_widths.size());
    stream_config.num_input_buses = uint32_t(input_widths.size());
    stream_config.output_bus_channels = output_widths.data();
    stream_config.input_bus_channels = input_widths.data();
    stream_config.output_routes = output_routes.data();
    stream_config.input_routes = input_routes.data();
    stream_config.num_output_routes = uint32_t(output_routes.size());
    stream_config.num_input_routes = uint32_t(input_routes.size());
    int32_t result = AUD_ERROR_FAILED;
    stream = aud_io_stream_open(session, &stream_config, &result);
    AUD_CHECK(stream != nullptr && result == AUD_OK);
    read();
    AUD_CHECK(aud_io_stream_start(stream) == AUD_OK);
  }

  ~Rig() { aud_io_session_destroy(session); }

  void read() {
    format.struct_size = sizeof(AudIoStreamFormat);
    AUD_CHECK(aud_io_stream_format(stream, &format) == AUD_OK);
  }

  // One callback; returns the interleaved output.
  std::vector<float> process(uint32_t frames, const float* input = nullptr) {
    std::vector<float> output(size_t{frames} * format.device_output_channels,
                              -1.0f);
    AUD_CHECK(aud_io_null_process(stream, input,
                                  output.empty() ? nullptr : output.data(),
                                  frames, aud_clock_now_ns()) == AUD_OK);
    return output;
  }

  int32_t setMap(uint32_t direction, const Routes& routes) {
    return aud_io_stream_set_map(stream, direction, routes.data(),
                                 uint32_t(routes.size()));
  }

  Buses buses;
  AudIoSession* session = nullptr;
  AudIoStream* stream = nullptr;
  AudIoStreamFormat format{};
};

// Whether `output`, from the sample position `position` on, holds on every
// device channel exactly the sum of the signals `routes` bring there.
bool exact(const std::vector<float>& output, uint32_t channels,
           const Routes& routes, int64_t position) {
  for (size_t i = 0; i < output.size(); ++i) {
    const uint32_t device = uint32_t(i % channels);
    const int64_t t = position + int64_t(i / channels);
    float expected = 0.0f;
    for (const AudIoChannelRoute& route : routes) {
      if (route.device_channel != device) continue;
      expected += signalOf(route.bus, route.bus_channel, t);
    }
    if (output[i] != expected) return false;
  }
  return true;
}

int64_t positionOf(AudIoStream* stream) {
  AudIoCounters counters{};
  counters.struct_size = sizeof(AudIoCounters);
  AUD_CHECK(aud_io_stream_counters(stream, &counters) == AUD_OK);
  return counters.last_time.sample_position + counters.last_time.frames;
}

}  // namespace

// A bus on the channels 3 and 4 of 8 is there bit for bit, and everywhere
// else is exactly 0, whatever the size of the callback.
AUD_TEST(map_a_bus_plays_on_the_channels_of_its_routes_only) {
  const Routes routes = {{0, 0, 2}, {0, 1, 3}};
  Rig rig(8, {2}, routes);
  AUD_CHECK(rig.format.output_channels == 2);
  AUD_CHECK(rig.format.device_output_channels == 8);
  int64_t position = 0;
  for (const uint32_t frames : {64u, 256u, 1000u, 3000u}) {
    AUD_CHECK(exact(rig.process(frames), 8, routes, position));
    position += frames;
  }
  AUD_CHECK(rig.buses.outputs == std::vector<uint32_t>({2}));
  AUD_CHECK(rig.buses.largest == 1024);
}

// Buses of other widths are separate for the render function; on the same
// device channel they add up, and one channel may play on several.
AUD_TEST(map_buses_on_the_same_channels_add_up) {
  const Routes routes = {{0, 0, 0}, {0, 1, 1}, {1, 0, 0},
                         {1, 1, 1}, {2, 0, 5}, {2, 0, 6}};
  Rig rig(8, {2, 2, 1}, routes);
  AUD_CHECK(rig.format.output_channels == 5);
  AUD_CHECK(exact(rig.process(500), 8, routes, 0));
  AUD_CHECK(rig.buses.outputs == std::vector<uint32_t>({2, 2, 1}));
}

// The inputs 1 and 5 reach two mono buses in the same frame.
AUD_TEST(map_two_inputs_reach_two_buses_in_the_same_frame) {
  for (const uint32_t frames : {64u, 256u, 1000u, 2500u}) {
    Rig rig(8, {}, {}, {1, 1}, {{0, 0, 0}, {1, 0, 4}});
    std::vector<float> input(size_t{frames} * 8);
    for (uint32_t f = 0; f < frames; ++f) {
      for (uint32_t d = 0; d < 8; ++d) input[f * 8 + d] = signalOf(d, 0, f);
    }
    rig.process(frames, input.data());
    AUD_CHECK(rig.buses.inputs == std::vector<uint32_t>({1, 1}));
    AUD_CHECK(rig.buses.captured.size() == 2);
    bool same = rig.buses.captured[0].size() == frames &&
                rig.buses.captured[1].size() == frames;
    for (uint32_t f = 0; same && f < frames; ++f) {
      same = rig.buses.captured[0][f] == signalOf(0, 0, f) &&
             rig.buses.captured[1][f] == signalOf(4, 0, f);
    }
    AUD_CHECK(same);
  }
}

// One device channel may feed several buses; an input channel without a
// route is silent.
AUD_TEST(map_an_input_channel_may_feed_several_buses) {
  Rig rig(4, {}, {}, {2, 1}, {{0, 0, 3}, {1, 0, 3}});
  std::vector<float> input(100 * 4, 0.25f);
  rig.process(100, input.data());
  AUD_CHECK(rig.buses.captured.size() == 3);
  AUD_CHECK(rig.buses.captured[0][50] == 0.25f);
  AUD_CHECK(rig.buses.captured[1][50] == 0.0f);
  AUD_CHECK(rig.buses.captured[2][50] == 0.25f);
}

// 32 channels each way carry 32 signals.
AUD_TEST(map_every_one_of_32_channels_carries_its_signal) {
  Routes routes;
  for (uint32_t c = 0; c < 32; ++c) routes.push_back({c / 8, c % 8, 31 - c});
  Rig rig(32, {8, 8, 8, 8}, routes, {8, 8, 8, 8}, routes);
  std::vector<float> input(100 * 32);
  for (uint32_t f = 0; f < 100; ++f) {
    for (uint32_t d = 0; d < 32; ++d) input[f * 32 + d] = signalOf(d, 0, f);
  }
  AUD_CHECK(exact(rig.process(100, input.data()), 32, routes, 0));
  bool captured = rig.buses.captured.size() == 32;
  for (uint32_t c = 0; captured && c < 32; ++c) {
    captured = rig.buses.captured[c][99] == signalOf(31 - c, 0, 99);
  }
  AUD_CHECK(captured);
}

// On a smaller device the buses keep their widths, a route beyond it is
// silent, and a mono device is opened with two channels.
AUD_TEST(map_a_route_beyond_the_device_is_silent) {
  for (const uint32_t device : {1u, 2u}) {
    Rig rig(device, {2, 2}, {{0, 0, 0}, {0, 1, 1}, {1, 0, 2}, {1, 1, 3}});
    AUD_CHECK(rig.format.device_output_channels == 2);
    AUD_CHECK(rig.format.output_channels == 4);
    AUD_CHECK(exact(rig.process(200), 2, {{0, 0, 0}, {0, 1, 1}}, 0));
  }
}

// A map changes while the stream plays: no step beyond the ramp, and after
// 5 ms exactly the new map.
AUD_TEST(map_a_change_fades_without_a_step) {
  for (const uint32_t frames : {64u, 256u, 1000u}) {
    Rig rig(8, {2}, {{0, 0, 0}, {0, 1, 1}});
    rig.buses.constant = true;
    rig.process(frames);
    const Routes moved = {{0, 0, 2}, {0, 1, 3}};
    AUD_CHECK(rig.setMap(AUD_IO_OUTPUT, moved) == AUD_OK);
    std::vector<float> output;
    while (output.size() < size_t{2 * kFadeFrames} * 8) {
      const std::vector<float> block = rig.process(frames);
      output.insert(output.end(), block.begin(), block.end());
    }
    float step = 0.0f;
    float error = 0.0f;
    float left = 0.5f;
    float right = 0.0f;
    for (size_t f = 0; f < output.size() / 8; ++f) {
      const float old_channel = output[f * 8];
      const float new_channel = output[f * 8 + 2];
      step = std::max({step, std::fabs(old_channel - left),
                       std::fabs(new_channel - right)});
      error = std::max(error, std::fabs(old_channel + new_channel - 0.5f));
      left = old_channel;
      right = new_channel;
    }
    AUD_CHECK(step <= 0.5f / float(kFadeFrames) * 1.01f);
    AUD_CHECK(error < 1e-6f);
    AUD_CHECK(output[(kFadeFrames - 2) * 8] > 0.0f);
    AUD_CHECK(output[(kFadeFrames - 1) * 8] == 0.0f);
    AUD_CHECK(output[(kFadeFrames - 1) * 8 + 2] == 0.5f);
    rig.buses.constant = false;
    const int64_t position = positionOf(rig.stream);
    AUD_CHECK(exact(rig.process(frames), 8, moved, position));
  }
}

// An input fades the same way.
AUD_TEST(map_a_change_of_the_input_fades_without_a_step) {
  Rig rig(8, {}, {}, {1}, {{0, 0, 0}});
  std::vector<float> input(100 * 8, 0.0f);
  for (uint32_t f = 0; f < 100; ++f) input[f * 8 + 4] = 0.5f;
  rig.process(100, input.data());
  AUD_CHECK(rig.setMap(AUD_IO_INPUT, {{0, 0, 4}}) == AUD_OK);
  for (int i = 0; i < 4; ++i) rig.process(100, input.data());
  const std::vector<float>& captured = rig.buses.captured[0];
  float step = 0.0f;
  for (size_t f = 1; f < captured.size(); ++f) {
    step = std::max(step, std::fabs(captured[f] - captured[f - 1]));
  }
  AUD_CHECK(captured[99] == 0.0f);
  AUD_CHECK(step <= 0.5f / float(kFadeFrames) * 1.01f);
  AUD_CHECK(captured[100 + kFadeFrames - 1] == 0.5f);
}

// Of many maps in a row the last one holds, also when they come in the
// middle of a fade; none makes a step.
AUD_TEST(map_the_last_of_several_changes_holds) {
  Rig rig(8, {1}, {{0, 0, 0}});
  rig.buses.constant = true;
  rig.process(64);
  std::vector<float> before(8, 0.0f);
  before[0] = 0.5f;
  float step = 0.0f;
  for (uint32_t i = 0; i < 40; ++i) {
    for (uint32_t n = 0; n < i % 4; ++n) {
      AUD_CHECK(rig.setMap(AUD_IO_OUTPUT, {{0, 0, (i + n) % 8}}) == AUD_OK);
    }
    const std::vector<float> output = rig.process(64);
    for (size_t s = 0; s < output.size(); ++s) {
      step = std::max(step, std::fabs(output[s] - before[s % 8]));
      before[s % 8] = output[s];
    }
  }
  AUD_CHECK(step <= 0.5f / float(kFadeFrames) * 1.01f);
  AUD_CHECK(rig.setMap(AUD_IO_OUTPUT, {{0, 0, 7}}) == AUD_OK);
  for (int i = 0; i < 10; ++i) rig.process(64);
  rig.buses.constant = false;
  const int64_t position = positionOf(rig.stream);
  AUD_CHECK(exact(rig.process(64), 8, {{0, 0, 7}}, position));
}

// While no callback runs a map holds at once: the first block has it.
AUD_TEST(map_a_change_holds_at_once_on_a_stopped_stream) {
  Rig rig(8, {1}, {{0, 0, 0}});
  rig.process(64);
  AUD_CHECK(aud_io_stream_stop(rig.stream) == AUD_OK);
  AUD_CHECK(rig.setMap(AUD_IO_OUTPUT, {{0, 0, 3}}) == AUD_OK);
  AUD_CHECK(rig.setMap(AUD_IO_OUTPUT, {{0, 0, 5}}) == AUD_OK);
  AUD_CHECK(aud_io_stream_start(rig.stream) == AUD_OK);
  const std::vector<float> output = rig.process(64);
  AUD_CHECK(output[0] == 0.0f);
  AUD_CHECK(output[3] == 0.0f);
  AUD_CHECK(output[5] != 0.0f);
}

// A device with other channels is no new format for a stream with a map: the
// render function goes on with its buses.
AUD_TEST(map_a_device_with_other_channels_is_no_new_format) {
  Rig rig(8, {2, 2}, {{0, 0, 0}, {0, 1, 1}, {1, 0, 4}, {1, 1, 5}});
  rig.process(64);
  const uint32_t generation = rig.format.generation;
  AUD_CHECK(aud_io_stream_set_devices(rig.stream, nullptr, nullptr, nullptr, 0, nullptr, 0) == AUD_OK);
  const int64_t deadline = aud_clock_now_ns() + 2'000'000'000;
  do {
    rig.read();
  } while (rig.format.device_output_channels == 8 &&
           aud_clock_now_ns() < deadline);
  while (aud_io_stream_state(rig.stream) != AUD_IO_STATE_RUNNING &&
         aud_clock_now_ns() < deadline) {
  }
  AUD_CHECK(rig.format.device_output_channels == 2);
  AUD_CHECK(rig.format.output_channels == 4);
  AUD_CHECK(rig.format.generation == generation);
  const std::vector<float> output = rig.process(64);
  AUD_CHECK(output[0] != 0.0f);
  AUD_CHECK(rig.buses.outputs == std::vector<uint32_t>({2, 2}));
}

// One direction may have a map and the other none.
AUD_TEST(map_one_direction_may_go_without) {
  Rig rig(8, {1}, {{0, 0, 6}});
  AUD_CHECK(rig.format.output_channels == 1);
  AUD_CHECK(rig.setMap(AUD_IO_INPUT, {{0, 0, 0}}) ==
            AUD_ERROR_INVALID_ARGUMENT);
}

// What is no map is refused, and the old routes stay.
AUD_TEST(map_wrong_routes_are_refused) {
  const Routes routes = {{0, 0, 2}, {1, 0, 2}};
  Rig rig(8, {1, 1}, routes, {1, 1}, {{0, 0, 0}});
  const std::vector<Routes> wrong = {
      {{2, 0, 0}},             // no such bus
      {{0, 1, 0}},             // no such channel of the bus
      {{0, 0, 32}},            // no device has it
      {{0, 0, 1}, {0, 0, 1}},  // twice
      Routes(65, AudIoChannelRoute{0, 0, 0}),
  };
  for (const Routes& map : wrong) {
    AUD_CHECK(rig.setMap(AUD_IO_OUTPUT, map) == AUD_ERROR_INVALID_ARGUMENT);
    AUD_CHECK(rig.setMap(AUD_IO_INPUT, map) == AUD_ERROR_INVALID_ARGUMENT);
  }
  // An output channel plays on two device channels, an input channel records
  // one.
  const Routes twice = {{0, 0, 1}, {0, 0, 2}};
  AUD_CHECK(rig.setMap(AUD_IO_INPUT, twice) == AUD_ERROR_INVALID_ARGUMENT);
  AUD_CHECK(rig.setMap(AUD_IO_DUPLEX, routes) == AUD_ERROR_INVALID_ARGUMENT);
  AUD_CHECK(aud_io_stream_set_map(rig.stream, AUD_IO_OUTPUT, nullptr, 1) ==
            AUD_ERROR_INVALID_ARGUMENT);
  AUD_CHECK(aud_io_stream_set_map(nullptr, AUD_IO_OUTPUT, nullptr, 0) ==
            AUD_ERROR_INVALID_ARGUMENT);
  AUD_CHECK(exact(rig.process(300), 8, routes, 0));
  // A map without a route is one: everything is silent.
  AUD_CHECK(rig.setMap(AUD_IO_OUTPUT, {}) == AUD_OK);
  rig.process(300);
  AUD_CHECK(exact(rig.process(300), 8, {}, 0));
}

// A configuration with buses its direction does not have, or of no width, is
// refused; the struct of API 4 has none.
AUD_TEST(map_wrong_buses_are_refused) {
  AudIoSessionConfig session_config{};
  session_config.struct_size = sizeof(AudIoSessionConfig);
  session_config.backend = AUD_IO_BACKEND_NULL;
  session_config.flags = AUD_IO_SESSION_MANUAL_CLOCK;
  AudIoSession* session = aud_io_session_create(&session_config);
  Buses buses;
  const std::vector<uint32_t> widths(17, 1);
  const uint32_t none = 0;
  const uint32_t wide = 33;
  AudIoStreamConfig config{};
  config.struct_size = sizeof(AudIoStreamConfig);
  config.direction = AUD_IO_OUTPUT;
  config.render = busesRender;
  config.render_user = &buses;
  const auto refused = [&] {
    int32_t result = AUD_OK;
    return aud_io_stream_open(session, &config, &result) == nullptr &&
           result == AUD_ERROR_INVALID_ARGUMENT;
  };
  config.num_output_buses = 17;
  config.output_bus_channels = widths.data();
  AUD_CHECK(refused());
  config.num_output_buses = 1;
  config.output_bus_channels = nullptr;
  AUD_CHECK(refused());
  config.output_bus_channels = &none;
  AUD_CHECK(refused());
  config.output_bus_channels = &wide;
  AUD_CHECK(refused());
  config.output_bus_channels = widths.data();
  config.num_input_buses = 1;
  config.input_bus_channels = widths.data();
  AUD_CHECK(refused());
  // A caller of API 4 ends the struct before the buses.
  config.struct_size = offsetof(AudIoStreamConfig, num_output_buses);
  config.start_position = 480;
  AudIoStream* stream = aud_io_stream_open(session, &config, nullptr);
  AUD_CHECK(stream != nullptr);
  AUD_CHECK(aud_io_stream_set_map(stream, AUD_IO_OUTPUT, nullptr, 0) ==
            AUD_ERROR_INVALID_ARGUMENT);
  AUD_CHECK(aud_io_stream_start(stream) == AUD_OK);
  std::vector<float> output(64 * 2);
  AUD_CHECK(aud_io_null_process(stream, nullptr, output.data(), 64,
                                aud_clock_now_ns()) == AUD_OK);
  AUD_CHECK(positionOf(stream) == 480 + 64);
  aud_io_session_destroy(session);
}

// Routes that come with the devices take over with them: the stream opens
// once. Wrong ones change nothing.
AUD_TEST(map_routes_change_together_with_the_devices) {
  Rig rig(4, {2}, {{0, 0, 0}, {0, 1, 1}});
  AUD_CHECK(aud_io_null_inject(rig.session, AUD_IO_FAULT_HOT_PLUG, 8) ==
            AUD_OK);
  const Routes wrong = {{1, 0, 0}};
  AUD_CHECK(aud_io_stream_set_devices(rig.stream, "null:usb:2", nullptr,
                                      wrong.data(), 1, nullptr, 0) ==
            AUD_ERROR_INVALID_ARGUMENT);
  AUD_CHECK(aud_io_stream_set_devices(rig.stream, "null:usb:2", nullptr,
                                      nullptr, 0, wrong.data(), 1) ==
            AUD_ERROR_INVALID_ARGUMENT);
  const Routes far = {{0, 0, 6}, {0, 1, 7}};
  AUD_CHECK(aud_io_stream_set_devices(rig.stream, "null:usb:2", nullptr,
                                      far.data(), 2, nullptr, 0) == AUD_OK);
  AudIoCounters counters{};
  counters.struct_size = sizeof(AudIoCounters);
  for (int i = 0; i < 3000 && counters.recoveries == 0; ++i) {
    std::this_thread::sleep_for(std::chrono::milliseconds(1));
    AUD_CHECK(aud_io_stream_counters(rig.stream, &counters) == AUD_OK);
  }
  rig.read();
  AUD_CHECK(rig.format.device_output_channels == 8);
  // Clean, without a fade: no block played with the old routes here.
  const std::vector<float> output = rig.process(100);
  bool only = true;
  bool sounds = false;
  for (size_t i = 0; i < output.size(); ++i) {
    if (i % 8 < 6) only = only && output[i] == 0.0f;
    else sounds = sounds || output[i] != 0.0f;
  }
  AUD_CHECK(only);
  AUD_CHECK(sounds);
  AUD_CHECK(aud_io_stream_counters(rig.stream, &counters) == AUD_OK);
  AUD_CHECK(counters.recoveries == 1);
}

// The map changes from the control thread while the device thread plays.
AUD_TEST(map_a_change_while_the_device_thread_plays) {
  AudIoSessionConfig session_config{};
  session_config.struct_size = sizeof(AudIoSessionConfig);
  session_config.backend = AUD_IO_BACKEND_NULL;
  AudIoSession* session = aud_io_session_create(&session_config);
  AUD_CHECK(aud_io_null_inject(session, AUD_IO_FAULT_HOT_PLUG, 8) == AUD_OK);
  Buses buses;
  const uint32_t width = 2;
  AudIoStreamConfig config{};
  config.struct_size = sizeof(AudIoStreamConfig);
  config.direction = AUD_IO_OUTPUT;
  config.output_device_id = "null:usb:1";
  config.render = busesRender;
  config.render_user = &buses;
  config.num_output_buses = 1;
  config.output_bus_channels = &width;
  AudIoStream* stream = aud_io_stream_open(session, &config, nullptr);
  AUD_CHECK(stream != nullptr);
  AUD_CHECK(aud_io_stream_start(stream) == AUD_OK);
  const int64_t end = aud_clock_now_ns() + 200'000'000;
  uint32_t i = 0;
  while (aud_clock_now_ns() < end) {
    const AudIoChannelRoute routes[] = {{0, 0, i % 7}, {0, 1, i % 7 + 1}};
    AUD_CHECK(aud_io_stream_set_map(stream, AUD_IO_OUTPUT, routes, 2) ==
              AUD_OK);
    if (i % 50 == 0) {
      AUD_CHECK(aud_io_stream_set_devices(
                    stream, i % 100 == 0 ? nullptr : "null:usb:1", nullptr, nullptr, 0, nullptr, 0) ==
                AUD_OK);
    }
    i += 1;
    const int64_t next = aud_clock_now_ns() + 200'000;
    while (aud_clock_now_ns() < next) {
    }
  }
  AUD_CHECK(i > 10);
  aud_io_session_destroy(session);
}

// What a backend that cannot open a device whole is asked for.
AUD_TEST(map_reach_goes_by_the_routes_on_a_chosen_device) {
  const AudIoChannelRoute routes[] = {{0, 0, 0}, {0, 1, 4}};
  AUD_CHECK(aud_io::ChannelMap::reachOf(routes, 0, false) == 2);
  AUD_CHECK(aud_io::ChannelMap::reachOf(routes, 1, false) == 2);
  AUD_CHECK(aud_io::ChannelMap::reachOf(routes, 2, false) == 5);
  AUD_CHECK(aud_io::ChannelMap::reachOf(routes, 0, true) == 1);
  AUD_CHECK(aud_io::ChannelMap::reachOf(routes, 1, true) == 1);
  AUD_CHECK(aud_io::ChannelMap::reachOf(routes, 2, true) == 5);
  AUD_CHECK(aud_io::reachedChannels(32, 5, true, true) == 6);
  AUD_CHECK(aud_io::reachedChannels(32, 5, true, false) == 5);
  AUD_CHECK(aud_io::reachedChannels(32, 5, false, true) == 2);
  AUD_CHECK(aud_io::reachedChannels(32, 1, false, false) == 1);
  AUD_CHECK(aud_io::reachedChannels(1, 0, false, true) == 1);
  AUD_CHECK(aud_io::ios::wantedChannels(32, 2) == 2);
  AUD_CHECK(aud_io::ios::wantedChannels(6, 0) == 6);
}
