#pragma once

#include <cstdint>
#include <string>
#include <vector>

namespace wd {

struct HardwareCapabilities {
    int cpuCores = 2;
    int totalRamMB = 4096;
    std::string gpuAdapterName = "Unknown Adapter";
    std::string d3d11FeatureLevel = "11_0";
    bool d3d11Supported = false;
    bool hardwareH264Decode = false;
    std::vector<std::string> supportedH264Profiles{"ConstrainedBaseline"};
    std::string maxH264Level = "4.1";
    int maxDecodeWidth = 1920;
    int maxDecodeHeight = 1080;
    int maxDecodeFps = 30;
    int monitorWidth = 1920;
    int monitorHeight = 1080;
    int monitorRefreshHz = 60;
};

class HardwareCapabilityDetector {
public:
    /// Probes CPU, RAM, DXGI/Direct3D 11 feature levels, DXVA2/D3D11 H.264 VLD hardware decode support,
    /// Media Foundation hardware MFT availability, and the target physical monitor's native mode.
    static HardwareCapabilities Detect(void* targetHwnd = nullptr);
};

} // namespace wd
