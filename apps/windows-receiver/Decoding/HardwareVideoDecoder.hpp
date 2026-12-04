#pragma once

#include <cstdint>
#include <functional>
#include <vector>

#ifdef _WIN32
#include <windows.h>
#include <d3d11.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mftransform.h>
#include <wrl/client.h>

namespace wd {

struct DecodedGpuFrame {
    Microsoft::WRL::ComPtr<ID3D11Texture2D> texture;
    UINT subresourceIndex = 0;
    uint32_t width = 0;
    uint32_t height = 0;
    double decodeDurationMs = 0.0;
    bool hardwareAccelerated = false;
};

/// Microsoft Media Foundation H.264 Decoder (`CLSID_CMSH264DecoderMFT`) integrated with
/// `IMFDXGIDeviceManager` and `CODECAPI_AVLowLatencyMode` (`VT_UI4 = 1`).
/// Outputs GPU-resident `ID3D11Texture2D` NV12 surfaces directly when DXVA is supported,
/// with a controlled software MFT staging-upload fallback for legacy consumer hardware.
class HardwareVideoDecoder {
public:
    HardwareVideoDecoder() = default;
    ~HardwareVideoDecoder();

    HardwareVideoDecoder(const HardwareVideoDecoder&) = delete;
    HardwareVideoDecoder& operator=(const HardwareVideoDecoder&) = delete;

    bool initialize(
        ID3D11Device* d3dDevice,
        IMFDXGIDeviceManager* dxgiManager,
        uint32_t initialWidth,
        uint32_t initialHeight,
        bool preferHardwareDXVA
    );

    void shutdown();

    /// Feeds an Annex-B H.264 access unit and invokes `onFrame` for each decoded NV12 surface.
    bool decodeAccessUnit(
        const uint8_t* annexBBytes,
        size_t byteLen,
        uint64_t timestampUs,
        const std::function<void(const DecodedGpuFrame&)>& onFrame
    );

    void flush();
    bool isUsingHardwareDXVA() const noexcept { return dxvaActive_; }

private:
    bool configureMediaTypes(uint32_t width, uint32_t height);
    bool negotiateOutputType();
    bool extractSoftwareBufferToTexture(IMFMediaBuffer* mediaBuf, DecodedGpuFrame& outFrame);

    Microsoft::WRL::ComPtr<ID3D11Device> d3dDevice_;
    Microsoft::WRL::ComPtr<ID3D11DeviceContext> d3dContext_;
    Microsoft::WRL::ComPtr<IMFDXGIDeviceManager> dxgiManager_;
    Microsoft::WRL::ComPtr<IMFTransform> decoderMft_;
    Microsoft::WRL::ComPtr<ID3D11Texture2D> swUploadTexture_;

    uint32_t configuredWidth_ = 1920;
    uint32_t configuredHeight_ = 1080;
    bool dxvaActive_ = false;
    bool mfStarted_ = false;
    bool allocatorProvidedByMft_ = false;
};

} // namespace wd
#endif
