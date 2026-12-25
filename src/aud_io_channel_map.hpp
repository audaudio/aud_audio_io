// @license
// Copyright (c) Audanika. All Rights Reserved.
//
// Use of this source code is governed by terms that can be
// found in the LICENSE file in the root of this package.

// The channel map of one direction of a stream: which channel of a bus goes
// to, or comes from, which channel of the device. The control thread
// publishes a new map while the stream runs, the audio thread takes it at
// the start of a block and fades from the old one to the new one, so that a
// moved bus makes no click. The audio thread neither allocates nor frees: it
// hands the old table back through a queue.

#ifndef AUD_IO_CHANNEL_MAP_HPP
#define AUD_IO_CHANNEL_MAP_HPP

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <memory>
#include <vector>

#include "aud_audio_io.h"
#include "aud_io_internal.hpp"
#include "aud_spsc_queue.hpp"

namespace aud_io {

// How long a new map takes to replace the old one.
constexpr double kMapFadeSeconds = 0.005;

class ChannelMap {
 public:
  ChannelMap() : active_(new Table()), retired_(4) {}

  ~ChannelMap() {
    collect();
    delete pending_.load(std::memory_order_acquire);
    delete from_;
    delete active_;
  }

  ChannelMap(const ChannelMap&) = delete;
  ChannelMap& operator=(const ChannelMap&) = delete;

  // Whether buses of `widths` channels and `routes` make a map: every route
  // names a channel that a bus and a device can have, and none is there
  // twice. A channel of an input bus records one channel of the device; an
  // output adds up what reaches the same one.
  static bool valid(const uint32_t* widths, uint32_t buses,
                    const AudIoChannelRoute* routes, uint32_t count,
                    bool input) {
    if (buses == 0 || buses > AUD_IO_MAX_BUSES || widths == nullptr ||
        count > AUD_IO_MAX_ROUTES || (routes == nullptr && count > 0)) {
      return false;
    }
    for (uint32_t b = 0; b < buses; ++b) {
      if (widths[b] == 0 || widths[b] > AUD_IO_MAX_CHANNELS) return false;
    }
    for (uint32_t i = 0; i < count; ++i) {
      const AudIoChannelRoute& route = routes[i];
      if (route.bus >= buses || route.bus_channel >= widths[route.bus] ||
          route.device_channel >= AUD_IO_MAX_CHANNELS) {
        return false;
      }
      for (uint32_t j = 0; j < i; ++j) {
        if (routes[j].bus == route.bus &&
            routes[j].bus_channel == route.bus_channel &&
            (input || routes[j].device_channel == route.device_channel)) {
          return false;
        }
      }
    }
    return true;
  }

  // The channels a device needs for every route: at least two of an output,
  // whose second channel is silent then, and one of an input.
  static uint32_t reachOf(const AudIoChannelRoute* routes, uint32_t count,
                          bool input) {
    uint32_t reach = input ? 1 : kDefaultChannels;
    for (uint32_t i = 0; i < count; ++i) {
      reach = std::max(reach, routes[i].device_channel + 1);
    }
    return reach;
  }

  // [control] Sets the widths of the buses, once, before the stream opens;
  // a map without widths is not used.
  void setBuses(const uint32_t* widths, uint32_t buses) {
    widths_.assign(widths, widths + buses);
  }

  // The widths of the buses; empty for a direction without a map.
  const std::vector<uint32_t>& widths() const { return widths_; }

  bool used() const { return !widths_.empty(); }

  // The channels of all buses.
  uint32_t planes() const {
    uint32_t sum = 0;
    for (const uint32_t width : widths_) sum += width;
    return sum;
  }

  // [control] Publishes valid routes. The audio thread takes them with its
  // next block, or after a fade that still runs; of several the last holds.
  void publish(const AudIoChannelRoute* routes, uint32_t count) {
    collect();
    auto table = std::make_unique<Table>();
    table->count = count;
    for (uint32_t i = 0; i < count; ++i) {
      uint32_t plane = routes[i].bus_channel;
      for (uint32_t b = 0; b < routes[i].bus; ++b) plane += widths_[b];
      table->routes[i] = {plane, routes[i].device_channel};
    }
    delete pending_.exchange(table.release(), std::memory_order_acq_rel);
  }

  // [control or worker, no callback runs] Takes what was published at once
  // and ends a fade: nothing sounds that could click.
  void settle() {
    delete from_;
    from_ = nullptr;
    Table* next = pending_.exchange(nullptr, std::memory_order_acq_rel);
    if (next == nullptr) return;
    delete active_;
    active_ = next;
  }

  // [control or worker, no callback runs] Sizes the fade for the rate.
  void prepare(double sampleRate) {
    settle();
    fadeFrames_ = std::max(
        1u, static_cast<uint32_t>(std::lround(sampleRate * kMapFadeSeconds)));
  }

  // [realtime] Adds the planes of the buses into `frames` interleaved frames
  // of `stride` device channels; a channel without a route is silent.
  void toDevice(const std::vector<float*>& planes, float* device,
                size_t stride, uint32_t frames) AUD_NONBLOCKING {
    std::memset(device, 0, sizeof(float) * stride * frames);
    apply(stride, frames,
          [&](const Route& route, uint32_t f, float gain) AUD_NONBLOCKING {
            device[f * stride + route.device] += planes[route.plane][f] * gain;
          });
  }

  // [realtime] Copies the routed channels of `frames` interleaved frames of
  // `stride` device channels into the planes of the buses; a channel without
  // a route is silent.
  void fromDevice(const float* device, size_t stride,
                  const std::vector<float*>& planes,
                  uint32_t frames) AUD_NONBLOCKING {
    for (float* plane : planes) std::memset(plane, 0, sizeof(float) * frames);
    apply(stride, frames,
          [&](const Route& route, uint32_t f, float gain) AUD_NONBLOCKING {
            planes[route.plane][f] += device[f * stride + route.device] * gain;
          });
  }

 private:
  struct Route {
    uint32_t plane;   // the channel, counted through all buses
    uint32_t device;  // the channel of the device
  };

  struct Table {
    uint32_t count = 0;
    Route routes[AUD_IO_MAX_ROUTES] = {};
  };

  // Runs `add(route, frame, gain)` for every frame of every route whose
  // channel the device has.
  template <typename Add>
  void apply(size_t stride, uint32_t frames, const Add& add) AUD_NONBLOCKING {
    take();
    const uint32_t fading =
        from_ == nullptr ? 0 : std::min(frames, fadeFrames_ - faded_);
    const auto gainOf = [&](uint32_t f) AUD_NONBLOCKING {
      return float(faded_ + f + 1) / float(fadeFrames_);
    };
    if (fading > 0) {
      for (uint32_t i = 0; i < from_->count; ++i) {
        const Route& route = from_->routes[i];
        if (route.device >= stride) continue;
        for (uint32_t f = 0; f < fading; ++f) add(route, f, 1.0f - gainOf(f));
      }
    }
    for (uint32_t i = 0; i < active_->count; ++i) {
      const Route& route = active_->routes[i];
      if (route.device >= stride) continue;
      for (uint32_t f = 0; f < fading; ++f) add(route, f, gainOf(f));
      for (uint32_t f = fading; f < frames; ++f) add(route, f, 1.0f);
    }
    faded_ += fading;
    retire();
  }

  // Starts the fade to a published table, once the last fade has ended.
  void take() AUD_NONBLOCKING {
    if (from_ != nullptr ||
        pending_.load(std::memory_order_relaxed) == nullptr) {
      return;
    }
    from_ = active_;
    active_ = pending_.exchange(nullptr, std::memory_order_acq_rel);
    faded_ = 0;
  }

  // Hands the old table back when the fade has ended. The control thread
  // collects with every map it publishes, so at most two wait; were the queue
  // full, the table would stay and the next fade wait for it.
  void retire() AUD_NONBLOCKING {
    if (from_ != nullptr && faded_ >= fadeFrames_ && retired_.push(from_)) {
      from_ = nullptr;
    }
  }

  // [control] Frees the tables the audio thread handed back.
  void collect() {
    Table* table = nullptr;
    while (retired_.pop(table)) delete table;
  }

  std::vector<uint32_t> widths_;

  // What the audio thread owns while the device runs.
  Table* active_;
  Table* from_ = nullptr;  // the table a fade leaves
  uint32_t faded_ = 0;     // the frames of the fade that have passed
  uint32_t fadeFrames_ = 1;

  // Between the threads.
  std::atomic<Table*> pending_{nullptr};
  AudSpscQueue<Table*> retired_;
};

}  // namespace aud_io

#endif  // AUD_IO_CHANNEL_MAP_HPP
