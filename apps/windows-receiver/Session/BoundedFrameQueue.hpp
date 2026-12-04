#pragma once

#include <cstdint>
#include <vector>
#include <deque>
#include <mutex>
#include <condition_variable>
#include <optional>
#include "wd_protocol_constants.h"

namespace wd {

struct EncodedAccessUnit {
    std::vector<uint8_t> annexBData;
    uint32_t rtpTimestamp = 0;
    uint64_t arrivalTimeUs = 0;
    bool isKeyframe = false;
};

/// Inspects Annex-B H.264 NAL units (`00 00 00 01` or `00 00 01`) to detect IDR slices (type 5) or SPS (type 7).
inline bool ContainsH264KeyframeNAL(const uint8_t* data, size_t size) noexcept {
    if (!data || size < 5) return false;
    size_t i = 0;
    while (i + 3 < size) {
        size_t scLen = 0;
        if (data[i] == 0x00 && data[i + 1] == 0x00 && data[i + 2] == 0x01) {
            scLen = 3;
        } else if (i + 4 < size && data[i] == 0x00 && data[i + 1] == 0x00 &&
                   data[i + 2] == 0x00 && data[i + 3] == 0x01) {
            scLen = 4;
        }
        if (scLen > 0 && (i + scLen) < size) {
            const uint8_t nalType = data[i + scLen] & 0x1FU;
            if (nalType == 5U || nalType == 7U) {
                return true;
            }
            i += scLen + 1;
        } else {
            ++i;
        }
    }
    return false;
}

/// Bounded producer-consumer access-unit queue preventing unbounded latency accumulation.
/// When capacity is exceeded, stale P-frames are evicted safely and `consumeKeyframeRequestFlag()`
/// signals the WebRTC receiver to send an immediate RTCP PLI keyframe request.
class BoundedFrameQueue {
public:
    explicit BoundedFrameQueue(size_t maxDepth = WD_WINDOWS_DECODE_QUEUE_DEPTH)
        : maxDepth_(maxDepth > 1 ? maxDepth : 2) {}

    /// Pushes an incoming access unit without blocking the network I/O thread.
    /// Returns `true` if a frame had to be dropped (caller should request an IDR keyframe).
    bool push(EncodedAccessUnit&& unit) {
        bool droppedAny = false;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (closed_) return false;

            if (unit.isKeyframe) {
                // Fresh IDR supersedes any queued stale delta frames!
                if (!queue_.empty()) {
                    droppedCount_ += queue_.size();
                    queue_.clear();
                }
                awaitingKeyframe_ = false;
                queue_.push_back(std::move(unit));
            } else {
                if (awaitingKeyframe_) {
                    // Cannot decode P-frames after a dropped reference frame; wait for clean IDR.
                    ++droppedCount_;
                    requestKeyframeFlag_ = true;
                    return true;
                }
                if (queue_.size() >= maxDepth_) {
                    // Queue overloaded: drop stale queued frames, mark broken reference chain, request IDR.
                    droppedCount_ += queue_.size() + 1;
                    queue_.clear();
                    awaitingKeyframe_ = true;
                    requestKeyframeFlag_ = true;
                    droppedAny = true;
                    return droppedAny;
                }
                queue_.push_back(std::move(unit));
            }
        }
        cv_.notify_one();
        return droppedAny;
    }

    /// Blocks up to `timeoutMs` waiting for the next decodable access unit (zero busy-waiting).
    std::optional<EncodedAccessUnit> popWait(uint32_t timeoutMs) {
        std::unique_lock<std::mutex> lock(mutex_);
        cv_.wait_for(lock, std::chrono::milliseconds(timeoutMs), [this] {
            return closed_ || !queue_.empty();
        });
        if (closed_ || queue_.empty()) {
            return std::nullopt;
        }
        EncodedAccessUnit front = std::move(queue_.front());
        queue_.pop_front();
        return front;
    }

    void markReferenceLostRequireKeyframe() {
        std::lock_guard<std::mutex> lock(mutex_);
        droppedCount_ += queue_.size();
        queue_.clear();
        awaitingKeyframe_ = true;
        requestKeyframeFlag_ = true;
    }

    bool consumeKeyframeRequestFlag() {
        std::lock_guard<std::mutex> lock(mutex_);
        const bool req = requestKeyframeFlag_;
        requestKeyframeFlag_ = false;
        return req;
    }

    size_t depth() const {
        std::lock_guard<std::mutex> lock(mutex_);
        return queue_.size();
    }

    uint64_t droppedFrames() const {
        std::lock_guard<std::mutex> lock(mutex_);
        return droppedCount_;
    }

    void reset() {
        std::lock_guard<std::mutex> lock(mutex_);
        queue_.clear();
        closed_ = false;
        awaitingKeyframe_ = true;
        requestKeyframeFlag_ = true;
    }

    void close() {
        {
            std::lock_guard<std::mutex> lock(mutex_);
            closed_ = true;
            queue_.clear();
        }
        cv_.notify_all();
    }

private:
    size_t maxDepth_;
    mutable std::mutex mutex_;
    std::condition_variable cv_;
    std::deque<EncodedAccessUnit> queue_;
    uint64_t droppedCount_ = 0;
    bool awaitingKeyframe_ = true;
    bool requestKeyframeFlag_ = false;
    bool closed_ = false;
};

} // namespace wd
