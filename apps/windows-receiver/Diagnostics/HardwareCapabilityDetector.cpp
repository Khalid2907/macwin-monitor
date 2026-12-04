#include "HardwareCapabilityDetector.hpp"

#ifdef _WIN32
#include <windows.h>
#include <d3d11.h>
#include <dxgi1_2.h>
#include <mfapi.h>
#include <mfidl.h>
#include <wrl/client.h>

using Microsoft::WRL::ComPtr;

namespace wd {

static std::string WideToUtf8(const wchar_t* wstr) {
    if (!wstr || !*wstr) return {};
    const int needed = WideCharToMultiByte(CP_UTF8, 0, wstr, -1, nullptr, 0, nullptr, nullptr);
    if (needed <= 1) return {};
    std::string out(static_cast<size_t>(needed - 1), '\0');
    WideCharToMultiByte(CP_UTF8, 0, wstr, -1, out.data(), needed, nullptr, nullptr);
    return out;
}

HardwareCapabilities HardwareCapabilityDetector::Detect(void* targetHwnd) {
    HardwareCapabilities caps;

    // 1. CPU & Physical Memory
    SYSTEM_INFO sysInfo{};
    GetNativeSystemInfo(&sysInfo);
    caps.cpuCores = static_cast<int>(sysInfo.dwNumberOfProcessors > 0 ? sysInfo.dwNumberOfProcessors : 2);

    MEMORYSTATUSEX memStatus{};
    memStatus.dwLength = sizeof(memStatus);
    if (GlobalMemoryStatusEx(&memStatus)) {
        caps.totalRamMB = static_cast<int>(memStatus.ullTotalPhys / (1024ULL * 1024ULL));
    }

    // 2. Physical Monitor Resolution & Refresh Rate
    HMONITOR hMon = MonitorFromWindow(static_cast<HWND>(targetHwnd), MONITOR_DEFAULTTOPRIMARY);
    MONITORINFOEXW monInfo{};
    monInfo.cbSize = sizeof(monInfo);
    if (GetMonitorInfoW(hMon, &monInfo)) {
        DEVMODEW devMode{};
        devMode.dmSize = sizeof(devMode);
        if (EnumDisplaySettingsExW(monInfo.szDevice, ENUM_CURRENT_SETTINGS, &devMode, 0)) {
            caps.monitorWidth = static_cast<int>(devMode.dmPelsWidth);
            caps.monitorHeight = static_cast<int>(devMode.dmPelsHeight);
            caps.monitorRefreshHz = (devMode.dmDisplayFrequency > 1)
                ? static_cast<int>(devMode.dmDisplayFrequency)
                : 60;
        }
    }

    // 3. DXGI Adapter & Direct3D 11 Video Device Inspection
    ComPtr<IDXGIFactory1> factory;
    if (SUCCEEDED(CreateDXGIFactory1(IID_PPV_ARGS(&factory)))) {
        ComPtr<IDXGIAdapter1> adapter;
        if (SUCCEEDED(factory->EnumAdapters1(0, &adapter))) {
            DXGI_ADAPTER_DESC1 desc{};
            if (SUCCEEDED(adapter->GetDesc1(&desc))) {
                caps.gpuAdapterName = WideToUtf8(desc.Description);
            }
        }
    }

    const D3D_FEATURE_LEVEL requestedLevels[] = {
        D3D_FEATURE_LEVEL_11_1,
        D3D_FEATURE_LEVEL_11_0,
        D3D_FEATURE_LEVEL_10_1,
        D3D_FEATURE_LEVEL_10_0
    };
    D3D_FEATURE_LEVEL achievedLevel = D3D_FEATURE_LEVEL_11_0;
    ComPtr<ID3D11Device> d3dDevice;
    ComPtr<ID3D11DeviceContext> d3dContext;

    HRESULT hr = D3D11CreateDevice(
        nullptr,
        D3D_DRIVER_TYPE_HARDWARE,
        nullptr,
        D3D11_CREATE_DEVICE_VIDEO_SUPPORT | D3D11_CREATE_DEVICE_BGRA_SUPPORT,
        requestedLevels,
        static_cast<UINT>(std::size(requestedLevels)),
        D3D11_SDK_VERSION,
        &d3dDevice,
        &achievedLevel,
        &d3dContext
    );

    if (FAILED(hr)) {
        // Retry without VIDEO_SUPPORT in case driver is older WDDM without DXVA D3D11 video interface
        hr = D3D11CreateDevice(
            nullptr,
            D3D_DRIVER_TYPE_HARDWARE,
            nullptr,
            D3D11_CREATE_DEVICE_BGRA_SUPPORT,
            requestedLevels,
            static_cast<UINT>(std::size(requestedLevels)),
            D3D11_SDK_VERSION,
            &d3dDevice,
            &achievedLevel,
            &d3dContext
        );
    }

    if (SUCCEEDED(hr) && d3dDevice) {
        caps.d3d11Supported = true;
        switch (achievedLevel) {
        case D3D_FEATURE_LEVEL_11_1: caps.d3d11FeatureLevel = "11_1"; break;
        case D3D_FEATURE_LEVEL_11_0: caps.d3d11FeatureLevel = "11_0"; break;
        case D3D_FEATURE_LEVEL_10_1: caps.d3d11FeatureLevel = "10_1"; break;
        default:                     caps.d3d11FeatureLevel = "10_0"; break;
        }

        // Check D3D11 Video Decoder H.264 VLD hardware profiles
        ComPtr<ID3D11VideoDevice> videoDevice;
        if (SUCCEEDED(d3dDevice.As(&videoDevice)) && videoDevice) {
            const UINT profileCount = videoDevice->GetVideoDecoderProfileCount();
            for (UINT i = 0; i < profileCount; ++i) {
                GUID prof{};
                if (SUCCEEDED(videoDevice->GetVideoDecoderProfile(i, &prof))) {
                    if (prof == D3D11_DECODER_PROFILE_H264_VLD_NOFGT ||
                        prof == D3D11_DECODER_PROFILE_H264_VLD_FGT) {
                        caps.hardwareH264Decode = true;
                        break;
                    }
                }
            }
        }
    }

    // 4. Determine safe profile, level, and decode limits based on actual runtime hardware
    if (caps.hardwareH264Decode) {
        caps.supportedH264Profiles = {"ConstrainedBaseline", "Main", "High"};
        if (achievedLevel >= D3D_FEATURE_LEVEL_11_0 && caps.totalRamMB >= 4096) {
            caps.maxH264Level = "5.1";
            caps.maxDecodeWidth = (caps.monitorWidth > 1920) ? 2560 : 1920;
            caps.maxDecodeHeight = (caps.monitorHeight > 1080) ? 1440 : 1080;
            caps.maxDecodeFps = 60;
        } else {
            caps.maxH264Level = "4.2";
            caps.maxDecodeWidth = 1920;
            caps.maxDecodeHeight = 1080;
            caps.maxDecodeFps = 60;
        }
    } else {
        // Software-decoding fallback for older PCs lacking H.264 DXVA
        caps.supportedH264Profiles = {"ConstrainedBaseline", "Main"};
        caps.maxH264Level = "4.0";
        if (caps.cpuCores >= 4 && caps.totalRamMB >= 4096) {
            caps.maxDecodeWidth = 1920;
            caps.maxDecodeHeight = 1080;
            caps.maxDecodeFps = 30;
        } else {
            caps.maxDecodeWidth = 1280;
            caps.maxDecodeHeight = 720;
            caps.maxDecodeFps = 30;
        }
    }

    return caps;
}

} // namespace wd
#endif
