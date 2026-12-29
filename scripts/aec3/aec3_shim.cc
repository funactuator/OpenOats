// A C face on WebRTC's audio processing module with only the echo canceller (AEC3) on, for WebRTCEchoCanceller.swift.
#include <new>

#include "modules/audio_processing/include/audio_processing.h"

#define EXPORT extern "C" __attribute__((visibility("default")))

namespace {
constexpr int kRate = 48000;
constexpr int kFrame = kRate / 100;

struct Canceller {
  rtc::scoped_refptr<webrtc::AudioProcessing> apm;
};
}  // namespace

EXPORT void* oats_aec3_new(void) {
  webrtc::AudioProcessing::Config config;
  config.echo_canceller.enabled = true;
  config.echo_canceller.mobile_mode = false;
  config.noise_suppression.enabled = false;
  config.gain_controller1.enabled = false;
  config.gain_controller2.enabled = false;
  config.transient_suppression.enabled = false;
  config.pipeline.maximum_internal_processing_rate = kRate;
  auto apm = webrtc::AudioProcessingBuilder().SetConfig(config).Create();
  if (!apm) return nullptr;
  auto* canceller = new (std::nothrow) Canceller{apm};
  return canceller;
}

EXPORT void oats_aec3_free(void* p) { delete static_cast<Canceller*>(p); }

// 10 ms of 48 kHz mono each; 0 on success.
EXPORT int oats_aec3_process(void* p, const float* mic, const float* reference, float* out) {
  auto& apm = *static_cast<Canceller*>(p)->apm;
  const webrtc::StreamConfig stream(kRate, 1);
  float played[kFrame];
  float* played_channels[] = {played};
  const float* reference_channels[] = {reference};
  if (int e = apm.ProcessReverseStream(reference_channels, stream, stream, played_channels)) return e;
  apm.set_stream_delay_ms(0);
  const float* mic_channels[] = {mic};
  float* out_channels[] = {out};
  return apm.ProcessStream(mic_channels, stream, stream, out_channels);
}
