#pragma once

#include <cstdint>
#include <array>
#include <mutex>
#include <algorithm>

namespace wd {

struct ReceiverStatsSnapshot {
    double fps = 0.0;
    double bitrateMbps = 0.0;
    double avgDecodeMs = 0.0;
    double p95DecodeMs = 0.0;
    double avgRenderMs = 0.0;
    double cpuUsagePercent = 0.0;
    double workingSetMB = 0.0;
    uint64_t framesReceived = 0;
    uint64_t framesDecoded = 0;
    uint64_t framesDroppedQueue = 0;
    bool hardwareDecoderActive = false;
};

class ReceiverDiagnostics {
public:
    ReceiverDiagnostics();

    void recordNetworkBytes(size_t bytes);
    void recordDecodeSample(double decodeMs, bool hwActive);
    void recordRenderSample(double renderMs);
    ReceiverStatsSnapshot snapshot(uint64_t queueDroppedFrames);

private:
    double sampleProcessCpuPercent();
    static double queryWorkingSetMB();

    std::mutex mutex_;
    std::array<double, 180> decodeRing_{};
    size_t decodeIdx_ = 0;
    size_t decodeCount_ = 0;

    std::array<double, 180> renderRing_{};
    size_t renderIdx_ = 0;
    size_t renderCount_ = 0;

    uint64_t totalFramesReceived_ = 0;
    uint64_t totalFramesDecoded_ = 0;
    uint64_t intervalBytes_ = 0;
    uint64_t intervalFrames_ = 0;
    uint64_t lastRateTickUs_ = 0;
    double cachedFps_ = 0.0;
    double cachedBitrateMbps_ = 0.0;
    bool hwDecoderActive_ = false;

    uint64_t prevProcKernelUser100ns_ = 0;
    uint64_t prevWall100ns_ = 0;
    uint32_t logicalCores_ = 1;
};

} // namespace wd
