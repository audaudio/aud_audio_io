// @license
// Copyright (c) Audanika. All Rights Reserved.
//
// Use of this source code is governed by terms that can be
// found in the LICENSE file in the root of this package.

// The native tests of the channels: a channel of a stream plays on and
// records from the device channel of its number and nowhere else, whatever
// the widths of the two. On the null backend with the manual clock.

#include <cstddef>
#include <cstdint>
#include <cstring>
#include <vector>

#include "aud_audio_io.h"
#include "aud_clock.h"
#include "aud_io_internal.hpp"
#include "aud_test.hpp"

namespace {

constexpr uint32_t kFrames = 100;

// The signal of channel `c` at frame `f`: different on every channel, in
// every frame, never 0, with bits a detour over another gain would change.
float signalOf(uint32_t c, uint32_t f) {
  const float sign = (c + f) % 2 == 0 ? 1.0f : -1.0f;
  return sign * (0.1f + 0.013f * float(c) + 0.0007f * float(f));
}

// Writes the signal of every output channel of bus 0; copies what the input
// bus holds into `input`.
struct Bus {
  uint32_t outputs = 0;
  uint32_t inputs = 0;
  std::vector<std::vector<float>> input;
};

int32_t busRender(void* user, const AudRenderRequest* request) {
  Bus& bus = *static_cast<Bus*>(user);
  if (request->num_output_buses > 0) {
    const AudAudioBus& output = request->outputs[0];
    bus.outputs = output.num_channels;
    for (uint32_t c = 0; c < output.num_channels; ++c) {
      for (uint32_t f = 0; f < request->frames; ++f) {
        output.channels[c][f] = signalOf(c, f);
      }
    }
  }
  if (request->num_input_buses > 0) {
    const AudAudioBus& input = request->inputs[0];
    bus.inputs = input.num_channels;
    for (uint32_t c = 0; c < input.num_channels && c < bus.input.size(); ++c) {
      std::memcpy(bus.input[c].data(), input.channels[c],
                  sizeof(float) * request->frames);
    }
  }
  return AUD_OK;
}

// A stream of `asked` channels on a null device of `device` channels.
struct Rig {
  Rig(uint32_t direction, uint32_t asked, uint32_t device) {
    AudIoSessionConfig config{};
    config.struct_size = sizeof(AudIoSessionConfig);
    config.backend = AUD_IO_BACKEND_NULL;
    config.directions = AUD_IO_DUPLEX;
    config.flags = AUD_IO_SESSION_MANUAL_CLOCK;
    session = aud_io_session_create(&config);
    AUD_CHECK(aud_io_null_inject(session, AUD_IO_FAULT_HOT_PLUG, device) ==
              AUD_OK);
    bus.input.assign(AUD_IO_MAX_CHANNELS, std::vector<float>(kFrames, -1.0f));
    AudIoStreamConfig stream_config{};
    stream_config.struct_size = sizeof(AudIoStreamConfig);
    stream_config.direction = direction;
    stream_config.output_device_id = "null:usb:1";
    stream_config.input_device_id = "null:usb:1";
    stream_config.output_channels = asked;
    stream_config.input_channels = asked;
    stream_config.render = busRender;
    stream_config.render_user = &bus;
    int32_t result = AUD_ERROR_FAILED;
    stream = aud_io_stream_open(session, &stream_config, &result);
    AUD_CHECK(stream != nullptr && result == AUD_OK);
    format.struct_size = sizeof(AudIoStreamFormat);
    AUD_CHECK(aud_io_stream_format(stream, &format) == AUD_OK);
    AUD_CHECK(aud_io_stream_start(stream) == AUD_OK);
  }

  ~Rig() { aud_io_session_destroy(session); }

  std::vector<float> process(const float* input = nullptr) {
    std::vector<float> output(size_t{kFrames} * format.device_output_channels,
                              -1.0f);
    AUD_CHECK(aud_io_null_process(stream, input, output.data(), kFrames,
                                  aud_clock_now_ns()) == AUD_OK);
    return output;
  }

  Bus bus;
  AudIoSession* session = nullptr;
  AudIoStream* stream = nullptr;
  AudIoStreamFormat format{};
};

struct Widths {
  uint32_t asked;
  uint32_t device;
  uint32_t opened;  // the channels the device is opened with
};

// Wide devices are opened whole; those of one or two as they always were.
const std::vector<Widths> kWidths = {
    {4, 8, 8}, {6, 8, 8},   {8, 8, 8}, {8, 2, 2}, {2, 8, 8}, {1, 2, 1},
    {1, 8, 8}, {32, 32, 32}, {2, 2, 2}, {1, 1, 1}, {2, 1, 2}, {8, 1, 2},
};

}  // namespace

// Every output channel is on the device channel of its number, bit for bit,
// and every other device channel is exactly 0.
AUD_TEST(mix_every_output_channel_plays_at_its_number) {
  for (const Widths& widths : kWidths) {
    Rig rig(AUD_IO_OUTPUT, widths.asked, widths.device);
    AUD_CHECK(rig.format.output_channels == widths.asked);
    AUD_CHECK(rig.format.device_output_channels == widths.opened);
    AUD_CHECK(rig.format.device_input_channels == 0);
    const std::vector<float> output = rig.process();
    AUD_CHECK(rig.bus.outputs == widths.asked);
    bool exact = true;
    for (uint32_t d = 0; d < widths.opened; ++d) {
      for (uint32_t f = 0; f < kFrames; ++f) {
        const float expected = d < widths.asked ? signalOf(d, f)
                               : widths.asked == 1 && d == 1
                                   ? signalOf(0, f)
                                   : 0.0f;
        exact = exact && output[f * widths.opened + d] == expected;
      }
    }
    AUD_CHECK(exact);
  }
}

// Every input channel holds the device channel of its number; one the device
// does not have is exactly 0.
AUD_TEST(mix_every_input_channel_records_its_number) {
  for (const Widths& widths : kWidths) {
    Rig rig(AUD_IO_INPUT, widths.asked, widths.device);
    AUD_CHECK(rig.format.input_channels == widths.asked);
    AUD_CHECK(rig.format.device_input_channels == widths.opened);
    std::vector<float> input(size_t{kFrames} * widths.opened);
    for (uint32_t d = 0; d < widths.opened; ++d) {
      for (uint32_t f = 0; f < kFrames; ++f) {
        input[f * widths.opened + d] = signalOf(d, f);
      }
    }
    rig.process(input.data());
    AUD_CHECK(rig.bus.inputs == widths.asked);
    bool exact = true;
    for (uint32_t c = 0; c < widths.asked; ++c) {
      for (uint32_t f = 0; f < kFrames; ++f) {
        const float expected = c < widths.opened ? signalOf(c, f) : 0.0f;
        exact = exact && rig.bus.input[c][f] == expected;
      }
    }
    AUD_CHECK(exact);
  }
}

// A stream that asks for no channels takes two of a wide device, the first.
AUD_TEST(mix_a_stream_that_asks_for_nothing_takes_two) {
  Rig rig(AUD_IO_DUPLEX, 0, 8);
  AUD_CHECK(rig.format.output_channels == 2);
  AUD_CHECK(rig.format.input_channels == 2);
  AUD_CHECK(rig.format.device_output_channels == 8);
  AUD_CHECK(rig.format.device_input_channels == 8);
  const std::vector<float> output = rig.process();
  AUD_CHECK(output[0] == signalOf(0, 0));
  AUD_CHECK(output[1] == signalOf(1, 0));
  AUD_CHECK(output[2] == 0.0f);
}

// What a backend is asked for: 0, which is all, of a wide device.
AUD_TEST(mix_a_wide_device_is_opened_without_a_conversion) {
  AUD_CHECK(aud_io::askedChannels(2, 8) == 0);
  AUD_CHECK(aud_io::askedChannels(0, 3) == 0);
  AUD_CHECK(aud_io::askedChannels(8, 2) == 2);
  AUD_CHECK(aud_io::askedChannels(1, 2) == 1);
  AUD_CHECK(aud_io::askedChannels(0, 1) == 1);
  AUD_CHECK(aud_io::askedChannels(0, 0) == 1);
  AUD_CHECK(aud_io::busChannels(0, 8) == 2);
  AUD_CHECK(aud_io::busChannels(6, 8) == 6);
}

// A caller of API 4 reads the format without the channels of the device.
AUD_TEST(mix_the_format_reads_for_api_4) {
  Rig rig(AUD_IO_OUTPUT, 2, 8);
  AudIoStreamFormat format{};
  format.struct_size = offsetof(AudIoStreamFormat, device_output_channels);
  format.device_output_channels = 77;
  AUD_CHECK(aud_io_stream_format(rig.stream, &format) == AUD_OK);
  AUD_CHECK(format.output_channels == 2);
  AUD_CHECK(format.device_output_channels == 77);
  format.struct_size -= 4;
  AUD_CHECK(aud_io_stream_format(rig.stream, &format) ==
            AUD_ERROR_INVALID_ARGUMENT);
}
