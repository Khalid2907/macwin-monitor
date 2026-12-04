#pragma once

#include <cstdint>
#include <string>
#include <mutex>

#ifdef _WIN32
#include <windows.h>
#include <d3d11.h>
#include <dxgi1_3.h>
#include <d2d1.h>
#include <dwrite.h>
#include <mfidl.h>
#include <wrl/client.h>
#include "Decoding/HardwareVideoDecoder.hpp"
#include "Diagnostics/ReceiverDiagnostics.hpp"

namespace wd {

/// Low-latency Direct3D 11 + DXGI Flip-Model renderer.
///
/// Features:
/// - Shares `ID3D11Device` + `IMFDXGIDeviceManager` directly with `HardwareVideoDecoder` (zero VRAM->RAM copies).
/// - Uses `ID3D11VideoProcessor` hardware BT.709 NV12->BGRA conversion & aspect-ratio letterboxing.
/// - Waitable 2-buffer `DXGI_SWAP_EFFECT_FLIP_DISCARD` swap chain (`MaximumFrameLatency = 1`).
/// - Retains last valid desktop frame on `RECONNECTING` with a non-intrusive status banner instead of a black screen.
/// - Toggleable borderless full-screen mode & optional diagnostics overlay (disabled by default).
/// - Recovers cleanly from `DXGI_ERROR_DEVICE_REMOVED` / `DXGI_ERROR_DEVICE_RESET`.
class DisplayRenderer {
public:
    DisplayRenderer() = default;
    ~DisplayRenderer();

    DisplayRenderer(const DisplayRenderer&) = delete;
    DisplayRenderer& operator=(const DisplayRenderer&) = delete;

    bool initialize(HWND hwnd);
    void shutdown();

    bool resize(uint32_t clientWidth, uint32_t clientHeight);

    /// Presents a newly decoded GPU frame and caches a GPU copy for reconnection hold.
    /// Returns `false` if a graphics-device reset occurred (`needsDeviceRecovery() == true`).
    bool presentDecodedFrame(
        const DecodedGpuFrame& frame,
        bool showReconnectingBanner,
        bool showDiagnosticsOverlay,
        const ReceiverStatsSnapshot& stats,
        double& outRenderMs
    );

    /// Re-presents the last valid frame (or idle status screen prior to first stream) during reconnection/idle.
    bool presentStatusOrHeldFrame(
        const std::wstring& statusBannerText,
        bool showDiagnosticsOverlay,
        const ReceiverStatsSnapshot& stats
    );

    void toggleBorderlessFullscreen(HWND hwnd);
    void exitBorderlessFullscreen(HWND hwnd);
    bool isFullscreen() const noexcept { return isFullscreen_; }

    bool needsDeviceRecovery() const noexcept { return deviceLost_; }
    bool recoverGraphicsDevice(HWND hwnd);

    ID3D11Device* device() const noexcept { return d3dDevice_.Get(); }
    IMFDXGIDeviceManager* dxgiDeviceManager() const noexcept { return dxgiManager_.Get(); }

private:
    bool createSwapChainResources(HWND hwnd, uint32_t width, uint32_t height);
    bool ensureVideoProcessor(uint32_t inputWidth, uint32_t inputHeight);
    bool blitNV12ToBackBuffer(ID3D11Texture2D* nv12Tex, UINT subresource, uint32_t srcW, uint32_t srcH);
    void drawOverlayBanner(const std::wstring& bannerText, bool drawDiag, const ReceiverStatsSnapshot& stats);
    RECT computeAspectRatioRect(uint32_t srcW, uint32_t srcH) const noexcept;

    Microsoft::WRL::ComPtr<ID3D11Device> d3dDevice_;
    Microsoft::WRL::ComPtr<ID3D11DeviceContext> d3dContext_;
    Microsoft::WRL::ComPtr<IMFDXGIDeviceManager> dxgiManager_;
    UINT dxgiResetToken_ = 0;

    Microsoft::WRL::ComPtr<IDXGISwapChain2> swapChain_;
    HANDLE frameLatencyWaitable_ = nullptr;
    Microsoft::WRL::ComPtr<ID3D11Texture2D> backBuffer_;
    Microsoft::WRL::ComPtr<ID3D11RenderTargetView> backBufferRTV_;

    Microsoft::WRL::ComPtr<ID3D11VideoDevice> videoDevice_;
    Microsoft::WRL::ComPtr<ID3D11VideoContext> videoContext_;
    Microsoft::WRL::ComPtr<ID3D11VideoProcessorEnumerator> vpEnumerator_;
    Microsoft::WRL::ComPtr<ID3D11VideoProcessor> videoProcessor_;
    Microsoft::WRL::ComPtr<ID3D11VideoProcessorOutputView> vpOutputView_;
    uint32_t vpConfiguredSrcW_ = 0;
    uint32_t vpConfiguredSrcH_ = 0;

    // Retained GPU NV12 texture so RECONNECTING holds the last crisp frame instead of turning black
    Microsoft::WRL::ComPtr<ID3D11Texture2D> heldNV12Texture_;
    uint32_t heldWidth_ = 0;
    uint32_t heldHeight_ = 0;

    // Direct2D / DirectWrite lightweight overlay for reconnection indicator & optional F9 diagnostics
    Microsoft::WRL::ComPtr<ID2D1Factory> d2dFactory_;
    Microsoft::WRL::ComPtr<IDWriteFactory> dwriteFactory_;
    Microsoft::WRL::ComPtr<IDWriteTextFormat> textFormat_;
    Microsoft::WRL::ComPtr<ID2D1RenderTarget> d2dTarget_;
    Microsoft::WRL::ComPtr<ID2D1SolidColorBrush> bgBrush_;
    Microsoft::WRL::ComPtr<ID2D1SolidColorBrush> fgBrush_;

    uint32_t clientWidth_ = 1280;
    uint32_t clientHeight_ = 720;
    bool allowTearing_ = false;
    bool deviceLost_ = false;
    bool isFullscreen_ = false;
    WINDOWPLACEMENT windowedPlacement_{sizeof(WINDOWPLACEMENT)};
    LONG_PTR savedWindowStyle_ = 0;
};

} // namespace wd
#endif
