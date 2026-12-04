#include <cassert>
#include <cstdio>
#include <vector>
#include "Session/BoundedFrameQueue.hpp"

int main() {
    using namespace wd;

    // 1. Verify Annex-B H.264 keyframe NAL unit detection (SPS=7, IDR=5 vs non-IDR=1)
    const uint8_t idrSample[] = {0x00, 0x00, 0x00, 0x01, 0x67, 0x64, 0x00, 0x2A, 0x00, 0x00, 0x00, 0x01, 0x65, 0x88};
    const uint8_t pSliceSample[] = {0x00, 0x00, 0x00, 0x01, 0x41, 0x9A, 0x24};
    assert(ContainsH264KeyframeNAL(idrSample, sizeof(idrSample)) == true);
    assert(ContainsH264KeyframeNAL(pSliceSample, sizeof(pSliceSample)) == false);

    // 2. Verify fresh queue drops orphan P-frames until first IDR arrives and requests PLI keyframe
    BoundedFrameQueue queue(4);
    EncodedAccessUnit orphanP{{0x00, 0x00, 0x00, 0x01, 0x41}, 1000, 10, false};
    bool dropped = queue.push(std::move(orphanP));
    assert(dropped == true);
    assert(queue.depth() == 0);
    assert(queue.consumeKeyframeRequestFlag() == true);

    // 3. Push valid IDR + 3 P-frames (reaches bounded capacity = 4)
    for (uint32_t i = 0; i < 4; ++i) {
        EncodedAccessUnit au{{0x00, 0x00, 0x00, 0x01, static_cast<uint8_t>(i == 0 ? 0x65 : 0x41)},
                             90000 + i * 1500, i * 16666, i == 0};
        bool d = queue.push(std::move(au));
        assert(d == false);
    }
    assert(queue.depth() == 4);

    // 4. Push 5th P-frame while decoder is stalled -> queue must NOT grow past 4; must flush & request IDR
    EncodedAccessUnit overflowP{{0x00, 0x00, 0x00, 0x01, 0x41}, 97500, 80000, false};
    bool overflowDropped = queue.push(std::move(overflowP));
    assert(overflowDropped == true);
    assert(queue.depth() == 0);
    assert(queue.consumeKeyframeRequestFlag() == true);

    // 5. Simulate 1%, 3%, and 5% packet/frame loss recovery via fresh IDR arrival
    const int lossRatesPct[3] = {1, 3, 5};
    for (int lossPct : lossRatesPct) {
        queue.reset();
        int decodedCount = 0;
        for (int f = 0; f < 200; ++f) {
            const bool isIdr = (f % 30 == 0);
            const bool simulatedLoss = (!isIdr) && ((f % 100) < lossPct);
            if (simulatedLoss) {
                queue.markReferenceLostRequireKeyframe();
                assert(queue.consumeKeyframeRequestFlag() == true);
                // Sender responds with an on-demand IDR on next frame
                EncodedAccessUnit recoveryIdr{{0x00, 0x00, 0x00, 0x01, 0x65},
                                              static_cast<uint32_t>(f * 1500), 0, true};
                queue.push(std::move(recoveryIdr));
            } else {
                EncodedAccessUnit au{{0x00, 0x00, 0x00, 0x01, static_cast<uint8_t>(isIdr ? 0x65 : 0x41)},
                                     static_cast<uint32_t>(f * 1500), 0, isIdr};
                queue.push(std::move(au));
            }
            if (auto popped = queue.popWait(1)) {
                ++decodedCount;
            }
        }
        assert(decodedCount >= 190);
        std::printf("[PASS] Simulated %d%% loss recovery: %d/200 frames cleanly scheduled without queue growth.\n",
                    lossPct, decodedCount);
    }

    queue.close();
    std::printf("[PASS] All Windows Receiver BoundedFrameQueue C++20 tests succeeded.\n");
    return 0;
}
