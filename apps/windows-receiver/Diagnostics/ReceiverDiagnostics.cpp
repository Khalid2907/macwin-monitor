#include "ReceiverDiagnostics.hpp"

#ifdef _WIN32
#include <windows.h>
#include <psapi.h>
#include <numeric>
#include <vector>

namespace wd {

static uint64_t NowMicroseconds() {
    LARGE_INTEGER freq{}, counter{};
    QueryPerformanceFrequency(&freq);
    QueryPerformanceCounter(&counter);
    return static_cast<uint64_t>((counter.QuadPart * 1000000ULL) / freq.QuadPart);
}

static uint64_t FileTimeToUInt64(const FILETIME& ft) {
    return (static_cast<uint64_t>(ft.dwHighDateTime) << 32) | ft.dwLowDateTime;
}

ReceiverDiagnostics::ReceiverDiagnostics() {
    SYSTEM_INFO si{};
    GetNativeSystemInfo(&si);
    logicalCores_ = (si.dwNumberOfProcessors > 0) ? si.dwNumberOfProcessors : 1;
    lastRateTickUs_ = NowMicroseconds();
}

void ReceiverDiagnostics::recordNetworkBytes(size_t bytes) {
    std::lock_guard<std::mutex> lock(mutex_);
    ++totalFramesReceived_;
    intervalBytes_ += bytes;
}

void ReceiverDiagnostics::recordDecodeSample(double decodeMs, bool hwActive) {
    std::lock_guard<std::mutex> lock(mutex_);
    decodeRing_[decodeIdx_] = decodeMs;
    decodeIdx_ = (decodeIdx_ + 1) % decodeRing_.size();
    if (decodeCount_ < decodeRing_.size()) ++decodeCount_;
    ++totalFramesDecoded_;
    ++intervalFrames_;
    hwDecoderActive_ = hwActive;

    const uint64_t nowUs = NowMicroseconds();
    const uint64_t elapsedUs = nowUs - lastRateTickUs_;
    if (elapsedUs >= 1000000ULL) {
        const double sec = static_cast<double>(elapsedUs) * 1e-6;
        cachedFps_ = static_cast<double>(intervalFrames_) / sec;
        cachedBitrateMbps_ = (static_cast<double>(intervalBytes_) * 8.0) / (sec * 1000000.0);
        intervalBytes_ = 0;
        intervalFrames_ = 0;
        lastRateTickUs_ = nowUs;
    }
}

void ReceiverDiagnostics::recordRenderSample(double renderMs) {
    std::lock_guard<std::mutex> lock(mutex_);
    renderRing_[renderIdx_] = renderMs;
    renderIdx_ = (renderIdx_ + 1) % renderRing_.size();
    if (renderCount_ < renderRing_.size()) ++renderCount_;
}

ReceiverStatsSnapshot ReceiverDiagnostics::snapshot(uint64_t queueDroppedFrames) {
    const double cpu = sampleProcessCpuPercent();
    const double ramMB = queryWorkingSetMB();

    std::lock_guard<std::mutex> lock(mutex_);
    ReceiverStatsSnapshot out{};
    out.fps = cachedFps_;
    out.bitrateMbps = cachedBitrateMbps_;
    out.cpuUsagePercent = cpu;
    out.workingSetMB = ramMB;
    out.framesReceived = totalFramesReceived_;
    out.framesDecoded = totalFramesDecoded_;
    out.framesDroppedQueue = queueDroppedFrames;
    out.hardwareDecoderActive = hwDecoderActive_;

    if (decodeCount_ > 0) {
        std::vector<double> vals(decodeRing_.begin(), decodeRing_.begin() + decodeCount_);
        std::sort(vals.begin(), vals.end());
        const double sum = std::accumulate(vals.begin(), vals.end(), 0.0);
        out.avgDecodeMs = sum / static_cast<double>(decodeCount_);
        out.p95DecodeMs = vals[std::min(decodeCount_ - 1, static_cast<size_t>(decodeCount_ * 0.95))];
    }
    if (renderCount_ > 0) {
        double sum = 0.0;
        for (size_t i = 0; i < renderCount_; ++i) sum += renderRing_[i];
        out.avgRenderMs = sum / static_cast<double>(renderCount_);
    }
    return out;
}

double ReceiverDiagnostics::sampleProcessCpuPercent() {
    FILETIME createFt{}, exitFt{}, kernelFt{}, userFt{}, nowFt{};
    if (!GetProcessTimes(GetCurrentProcess(), &createFt, &exitFt, &kernelFt, &userFt)) {
        return 0.0;
    }
    GetSystemTimeAsFileTime(&nowFt);

    const uint64_t proc100ns = FileTimeToUInt64(kernelFt) + FileTimeToUInt64(userFt);
    const uint64_t wall100ns = FileTimeToUInt64(nowFt);

    std::lock_guard<std::mutex> lock(mutex_);
    if (prevWall100ns_ == 0 || wall100ns <= prevWall100ns_) {
        prevProcKernelUser100ns_ = proc100ns;
        prevWall100ns_ = wall100ns;
        return 0.0;
    }

    const uint64_t dProc = (proc100ns >= prevProcKernelUser100ns_) ? (proc100ns - prevProcKernelUser100ns_) : 0;
    const uint64_t dWall = wall100ns - prevWall100ns_;
    prevProcKernelUser100ns_ = proc100ns;
    prevWall100ns_ = wall100ns;

    const double pct = (static_cast<double>(dProc) / (static_cast<double>(dWall) * logicalCores_)) * 100.0;
    return std::clamp(pct, 0.0, 100.0);
}

double ReceiverDiagnostics::queryWorkingSetMB() {
    PROCESS_MEMORY_COUNTERS pmc{};
    pmc.cb = sizeof(pmc);
    if (K32GetProcessMemoryInfo(GetCurrentProcess(), &pmc, sizeof(pmc))) {
        return static_cast<double>(pmc.WorkingSetSize) / (1024.0 * 1024.0);
    }
    return 0.0;
}

} // namespace wd
#endif
