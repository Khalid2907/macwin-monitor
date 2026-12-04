#include "DisplayRenderer.hpp"

#ifdef _WIN32
#include <d3d11_4.h>
#include <dxgi1_5.h>
#include <cstdio>
#include "wd_protocol_constants.h"

using Microsoft::WRL::ComPtr;

namespace wd {

DisplayRenderer::~DisplayRenderer() {
    shutdown();
}

bool DisplayRenderer::initialize(HWND hwnd) {
    shutdown();
    if (!hwnd) return false;

    RECT rc{};
    GetClientRect(hwnd, &rc);
    clientWidth_ = static_cast<uint32_t>(std::max<LONG>(64, rc.right - rc.left));
    clientHeight_ = static_cast<uint32_t>(std::max<LONG>(64, rc.bottom - rc.top));

    const D3D_FEATURE_LEVEL levels[] = {
        D3D_FEATURE_LEVEL_11_1,
        D3D_FEATURE_LEVEL_11_0,
        D3D_FEATURE_LEVEL_10_1,
        D3D_FEATURE_LEVEL_10_0
    };
    D3D_FEATURE_LEVEL featureLevel = D3D_FEATURE_LEVEL_11_0;

    UINT flags = D3D11_CREATE_DEVICE_BGRA_SUPPORT | D3D11_CREATE_DEVICE_VIDEO_SUPPORT;
    HRESULT hr = D3D11CreateDevice(
        nullptr,
        D3D_DRIVER_TYPE_HARDWARE,
        nullptr,
        flags,
        levels,
        static_cast<UINT>(std::size(levels)),
        D3D11_SDK_VERSION,
        &d3dDevice_,
        &featureLevel,
        &d3dContext_
    );
    if (FAILED(hr)) {
        flags = D3D11_CREATE_DEVICE_BGRA_SUPPORT;
        hr = D3D11CreateDevice(
            nullptr,
            D3D_DRIVER_TYPE_HARDWARE,
            nullptr,
            flags,
            levels,
            static_cast<UINT>(std::size(levels)),
            D3D11_SDK_VERSION,
            &d3dDevice_,
            &featureLevel,
            &d3dContext_
        );
        if (FAILED(hr)) return false;
    }

    // Enable D3D11 multithread protection required for Media Foundation DXVA surface sharing
    ComPtr<ID3D11Multithread> mt;
    if (SUCCEEDED(d3dDevice_.As(&mt)) && mt) {
        mt->SetMultithreadProtected(TRUE);
    }

    if (FAILED(MFCreateDXGIDeviceManager(&dxgiResetToken_, &dxgiManager_)) ||
        FAILED(dxgiManager_->ResetDevice(d3dDevice_.Get(), dxgiResetToken_))) {
        return false;
    }

    d3dDevice_.As(&videoDevice_);
    d3dContext_.As(&videoContext_);

    D2D1CreateFactory(
        D2D1_FACTORY_TYPE_SINGLE_THREADED,
        __uuidof(ID2D1Factory),
        nullptr,
        reinterpret_cast<void**>(d2dFactory_.GetAddressOf())
    );
    DWriteCreateFactory(
        DWRITE_FACTORY_TYPE_SHARED,
        __uuidof(IDWriteFactory),
        reinterpret_cast<IUnknown**>(dwriteFactory_.GetAddressOf())
    );
    if (dwriteFactory_) {
        dwriteFactory_->CreateTextFormat(
            L"Consolas",
            nullptr,
            DWRITE_FONT_WEIGHT_SEMI_BOLD,
            DWRITE_FONT_STYLE_NORMAL,
            DWRITE_FONT_STRETCH_NORMAL,
            14.0f,
            L"en-us",
            &textFormat_
        );
    }

    deviceLost_ = false;
    return createSwapChainResources(hwnd, clientWidth_, clientHeight_);
}

void DisplayRenderer::shutdown() {
    bgBrush_.Reset();
    fgBrush_.Reset();
    d2dTarget_.Reset();
    textFormat_.Reset();
    dwriteFactory_.Reset();
    d2dFactory_.Reset();

    vpOutputView_.Reset();
    videoProcessor_.Reset();
    vpEnumerator_.Reset();
    videoContext_.Reset();
    videoDevice_.Reset();

    heldNV12Texture_.Reset();
    backBufferRTV_.Reset();
    backBuffer_.Reset();

    if (frameLatencyWaitable_) {
        CloseHandle(frameLatencyWaitable_);
        frameLatencyWaitable_ = nullptr;
    }
    swapChain_.Reset();
    dxgiManager_.Reset();
    d3dContext_.Reset();
    d3dDevice_.Reset();
}

bool DisplayRenderer::createSwapChainResources(HWND hwnd, uint32_t width, uint32_t height) {
    ComPtr<IDXGIDevice> dxgiDevice;
    if (FAILED(d3dDevice_.As(&dxgiDevice))) return false;

    ComPtr<IDXGIAdapter> adapter;
    if (FAILED(dxgiDevice->GetAdapter(&adapter))) return false;

    ComPtr<IDXGIFactory2> factory2;
    if (FAILED(adapter->GetParent(IID_PPV_ARGS(&factory2)))) return false;

    ComPtr<IDXGIFactory5> factory5;
    if (SUCCEEDED(factory2.As(&factory5)) && factory5) {
        BOOL tearing = FALSE;
        if (SUCCEEDED(factory5->CheckFeatureSupport(DXGI_FEATURE_PRESENT_ALLOW_TEARING, &tearing, sizeof(tearing)))) {
            allowTearing_ = (tearing == TRUE);
        }
    }

    DXGI_SWAP_CHAIN_DESC1 scDesc{};
    scDesc.Width = width;
    scDesc.Height = height;
    scDesc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    scDesc.Stereo = FALSE;
    scDesc.SampleDesc.Count = 1;
    scDesc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
    scDesc.BufferCount = WD_WINDOWS_SWAPCHAIN_BUFFERS; // Minimal 2-buffer flip queue
    scDesc.Scaling = DXGI_SCALING_NONE;
    scDesc.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;
    scDesc.AlphaMode = DXGI_ALPHA_MODE_IGNORE;
    scDesc.Flags = DXGI_SWAP_CHAIN_FLAG_FRAME_LATENCY_WAITABLE_OBJECT |
                   (allowTearing_ ? DXGI_SWAP_CHAIN_FLAG_ALLOW_TEARING : 0);

    ComPtr<IDXGISwapChain1> sc1;
    if (FAILED(factory2->CreateSwapChainForHwnd(d3dDevice_.Get(), hwnd, &scDesc, nullptr, nullptr, &sc1))) {
        // Fallback for older Windows 10 drivers lacking waitable object flag
        scDesc.Flags = 0;
        if (FAILED(factory2->CreateSwapChainForHwnd(d3dDevice_.Get(), hwnd, &scDesc, nullptr, nullptr, &sc1))) {
            return false;
        }
    }

    factory2->MakeWindowAssociation(hwnd, DXGI_MWA_NO_ALT_ENTER);
    sc1.As(&swapChain_);
    if (swapChain_ && (scDesc.Flags & DXGI_SWAP_CHAIN_FLAG_FRAME_LATENCY_WAITABLE_OBJECT)) {
        swapChain_->SetMaximumFrameLatency(1);
        frameLatencyWaitable_ = swapChain_->GetFrameLatencyWaitableObject();
    }

    return resize(width, height);
}

bool DisplayRenderer::resize(uint32_t width, uint32_t height) {
    if (!swapChain_) return false;
    clientWidth_ = std::max(64U, width);
    clientHeight_ = std::max(64U, height);

    bgBrush_.Reset();
    fgBrush_.Reset();
    d2dTarget_.Reset();
    vpOutputView_.Reset();
    backBufferRTV_.Reset();
    backBuffer_.Reset();
    d3dContext_->Flush();

    const UINT flags = (frameLatencyWaitable_ ? DXGI_SWAP_CHAIN_FLAG_FRAME_LATENCY_WAITABLE_OBJECT : 0) |
                       (allowTearing_ ? DXGI_SWAP_CHAIN_FLAG_ALLOW_TEARING : 0);
    HRESULT hr = swapChain_->ResizeBuffers(
        WD_WINDOWS_SWAPCHAIN_BUFFERS,
        clientWidth_,
        clientHeight_,
        DXGI_FORMAT_B8G8R8A8_UNORM,
        flags
    );
    if (hr == DXGI_ERROR_DEVICE_REMOVED || hr == DXGI_ERROR_DEVICE_RESET) {
        deviceLost_ = true;
        return false;
    }
    if (FAILED(hr)) return false;

    if (FAILED(swapChain_->GetBuffer(0, IID_PPV_ARGS(&backBuffer_)))) return false;
    if (FAILED(d3dDevice_->CreateRenderTargetView(backBuffer_.Get(), nullptr, &backBufferRTV_))) return false;

    if (d2dFactory_) {
        ComPtr<IDXGISurface> dxgiSurf;
        if (SUCCEEDED(backBuffer_.As(&dxgiSurf))) {
            D2D1_RENDER_TARGET_PROPERTIES props = D2D1::RenderTargetProperties(
                D2D1_RENDER_TARGET_TYPE_DEFAULT,
                D2D1::PixelFormat(DXGI_FORMAT_B8G8R8A8_UNORM, D2D1_ALPHA_MODE_PREMULTIPLIED)
            );
            if (SUCCEEDED(d2dFactory_->CreateDxgiSurfaceRenderTarget(dxgiSurf.Get(), &props, &d2dTarget_))) {
                d2dTarget_->CreateSolidColorBrush(D2D1::ColorF(0.06f, 0.08f, 0.12f, 0.82f), &bgBrush_);
                d2dTarget_->CreateSolidColorBrush(D2D1::ColorF(0.95f, 0.97f, 1.0f, 1.0f), &fgBrush_);
            }
        }
    }

    if (vpEnumerator_ && videoDevice_) {
        D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC outDesc{};
        outDesc.ViewDimension = D3D11_VPOV_DIMENSION_TEXTURE2D;
        videoDevice_->CreateVideoProcessorOutputView(backBuffer_.Get(), vpEnumerator_.Get(), &outDesc, &vpOutputView_);
    }

    return true;
}

bool DisplayRenderer::ensureVideoProcessor(uint32_t inputWidth, uint32_t inputHeight) {
    if (!videoDevice_ || !videoContext_ || !backBuffer_) return false;
    if (videoProcessor_ && vpOutputView_ &&
        vpConfiguredSrcW_ == inputWidth && vpConfiguredSrcH_ == inputHeight) {
        return true;
    }

    vpOutputView_.Reset();
    videoProcessor_.Reset();
    vpEnumerator_.Reset();

    D3D11_VIDEO_PROCESSOR_CONTENT_DESC contentDesc{};
    contentDesc.InputFrameFormat = D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE;
    contentDesc.InputWidth = inputWidth;
    contentDesc.InputHeight = inputHeight;
    contentDesc.OutputWidth = clientWidth_;
    contentDesc.OutputHeight = clientHeight_;
    contentDesc.Usage = D3D11_VIDEO_USAGE_OPTIMAL_SPEED;

    if (FAILED(videoDevice_->CreateVideoProcessorEnumerator(&contentDesc, &vpEnumerator_))) return false;
    if (FAILED(videoDevice_->CreateVideoProcessor(vpEnumerator_.Get(), 0, &videoProcessor_))) return false;

    D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC outDesc{};
    outDesc.ViewDimension = D3D11_VPOV_DIMENSION_TEXTURE2D;
    if (FAILED(videoDevice_->CreateVideoProcessorOutputView(
            backBuffer_.Get(), vpEnumerator_.Get(), &outDesc, &vpOutputView_))) {
        return false;
    }

    // Set ITU-R BT.709 color space matching macOS VideoToolbox H.264 output
    D3D11_VIDEO_PROCESSOR_COLOR_SPACE cs{};
    cs.Usage = 0;
    cs.RGB_Range = 0;      // Full RGB 0-255 on desktop monitor
    cs.YCbCr_Matrix = 1;   // BT.709
    cs.Nominal_Range = 1;  // Studio YUV 16-235 (`420YpCbCr8BiPlanarVideoRange`)
    videoContext_->VideoProcessorSetStreamColorSpace(videoProcessor_.Get(), 0, &cs);
    videoContext_->VideoProcessorSetStreamAutoProcessingMode(videoProcessor_.Get(), 0, FALSE);

    vpConfiguredSrcW_ = inputWidth;
    vpConfiguredSrcH_ = inputHeight;
    return true;
}

RECT DisplayRenderer::computeAspectRatioRect(uint32_t srcW, uint32_t srcH) const noexcept {
    if (srcW == 0 || srcH == 0) {
        return RECT{0, 0, static_cast<LONG>(clientWidth_), static_cast<LONG>(clientHeight_)};
    }
    const double winAspect = static_cast<double>(clientWidth_) / static_cast<double>(clientHeight_);
    const double srcAspect = static_cast<double>(srcW) / static_cast<double>(srcH);

    uint32_t dstW = clientWidth_;
    uint32_t dstH = clientHeight_;
    if (winAspect > srcAspect) {
        dstW = static_cast<uint32_t>(static_cast<double>(clientHeight_) * srcAspect);
    } else {
        dstH = static_cast<uint32_t>(static_cast<double>(clientWidth_) / srcAspect);
    }
    const LONG x = static_cast<LONG>((clientWidth_ - dstW) / 2);
    const LONG y = static_cast<LONG>((clientHeight_ - dstH) / 2);
    return RECT{x, y, x + static_cast<LONG>(dstW), y + static_cast<LONG>(dstH)};
}

bool DisplayRenderer::blitNV12ToBackBuffer(
    ID3D11Texture2D* nv12Tex,
    UINT subresource,
    uint32_t srcW,
    uint32_t srcH
) {
    if (!ensureVideoProcessor(srcW, srcH)) return false;

    D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC inDesc{};
    inDesc.FourCC = 0;
    inDesc.ViewDimension = D3D11_VPIV_DIMENSION_TEXTURE2D;
    inDesc.Texture2D.MipSlice = 0;
    inDesc.Texture2D.ArraySlice = subresource;

    ComPtr<ID3D11VideoProcessorInputView> inView;
    if (FAILED(videoDevice_->CreateVideoProcessorInputView(
            nv12Tex, vpEnumerator_.Get(), &inDesc, &inView))) {
        return false;
    }

    const RECT srcRect{0, 0, static_cast<LONG>(srcW), static_cast<LONG>(srcH)};
    const RECT dstRect = computeAspectRatioRect(srcW, srcH);
    const RECT targetRect{0, 0, static_cast<LONG>(clientWidth_), static_cast<LONG>(clientHeight_)};

    videoContext_->VideoProcessorSetStreamSourceRect(videoProcessor_.Get(), 0, TRUE, &srcRect);
    videoContext_->VideoProcessorSetStreamDestRect(videoProcessor_.Get(), 0, TRUE, &dstRect);
    videoContext_->VideoProcessorSetOutputTargetRect(videoProcessor_.Get(), TRUE, &targetRect);

    D3D11_VIDEO_PROCESSOR_STREAM streamData{};
    streamData.Enable = TRUE;
    streamData.pInputSurface = inView.Get();

    return SUCCEEDED(videoContext_->VideoProcessorBlt(
        videoProcessor_.Get(), vpOutputView_.Get(), 0, 1, &streamData));
}

bool DisplayRenderer::presentDecodedFrame(
    const DecodedGpuFrame& frame,
    bool showReconnectingBanner,
    bool showDiagnosticsOverlay,
    const ReceiverStatsSnapshot& stats,
    double& outRenderMs
) {
    if (!swapChain_ || !frame.texture) return false;

    if (frameLatencyWaitable_) {
        WaitForSingleObjectEx(frameLatencyWaitable_, 16, TRUE);
    }

    LARGE_INTEGER freq{}, t0{}, t1{};
    QueryPerformanceFrequency(&freq);
    QueryPerformanceCounter(&t0);

    const float clearBlack[4] = {0.0f, 0.0f, 0.0f, 1.0f};
    if (backBufferRTV_) {
        d3dContext_->ClearRenderTargetView(backBufferRTV_.Get(), clearBlack);
    }

    blitNV12ToBackBuffer(frame.texture.Get(), frame.subresourceIndex, frame.width, frame.height);

    // Copy subresource on GPU into `heldNV12Texture_` so RECONNECTING preserves last valid frame
    if (!heldNV12Texture_ || heldWidth_ != frame.width || heldHeight_ != frame.height) {
        heldNV12Texture_.Reset();
        D3D11_TEXTURE2D_DESC holdDesc{};
        holdDesc.Width = frame.width;
        holdDesc.Height = frame.height;
        holdDesc.MipLevels = 1;
        holdDesc.ArraySize = 1;
        holdDesc.Format = DXGI_FORMAT_NV12;
        holdDesc.SampleDesc.Count = 1;
        holdDesc.Usage = D3D11_USAGE_DEFAULT;
        holdDesc.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;
        if (SUCCEEDED(d3dDevice_->CreateTexture2D(&holdDesc, nullptr, &heldNV12Texture_))) {
            heldWidth_ = frame.width;
            heldHeight_ = frame.height;
        }
    }
    if (heldNV12Texture_) {
        d3dContext_->CopySubresourceRegion(
            heldNV12Texture_.Get(), 0, 0, 0, 0,
            frame.texture.Get(), frame.subresourceIndex, nullptr
        );
    }

    drawOverlayBanner(
        showReconnectingBanner ? L"Connection interrupted — Reconnecting to MacBook…" : L"",
        showDiagnosticsOverlay,
        stats
    );

    HRESULT hr = swapChain_->Present(1, 0);
    QueryPerformanceCounter(&t1);
    outRenderMs = (static_cast<double>(t1.QuadPart - t0.QuadPart) * 1000.0) / static_cast<double>(freq.QuadPart);

    if (hr == DXGI_ERROR_DEVICE_REMOVED || hr == DXGI_ERROR_DEVICE_RESET) {
        deviceLost_ = true;
        return false;
    }
    return SUCCEEDED(hr);
}

bool DisplayRenderer::presentStatusOrHeldFrame(
    const std::wstring& statusBannerText,
    bool showDiagnosticsOverlay,
    const ReceiverStatsSnapshot& stats
) {
    if (!swapChain_) return false;
    const float bg[4] = {0.05f, 0.06f, 0.09f, 1.0f};
    if (backBufferRTV_) {
        d3dContext_->ClearRenderTargetView(backBufferRTV_.Get(), bg);
    }
    if (heldNV12Texture_ && heldWidth_ > 0 && heldHeight_ > 0) {
        blitNV12ToBackBuffer(heldNV12Texture_.Get(), 0, heldWidth_, heldHeight_);
    }
    drawOverlayBanner(statusBannerText, showDiagnosticsOverlay, stats);

    HRESULT hr = swapChain_->Present(1, 0);
    if (hr == DXGI_ERROR_DEVICE_REMOVED || hr == DXGI_ERROR_DEVICE_RESET) {
        deviceLost_ = true;
        return false;
    }
    return SUCCEEDED(hr);
}

void DisplayRenderer::drawOverlayBanner(
    const std::wstring& bannerText,
    bool drawDiag,
    const ReceiverStatsSnapshot& stats
) {
    if (!d2dTarget_ || !textFormat_ || !bgBrush_ || !fgBrush_) return;
    if (bannerText.empty() && !drawDiag) return;

    d2dTarget_->BeginDraw();

    if (!bannerText.empty()) {
        const D2D1_RECT_F pill = D2D1::RectF(20.0f, 20.0f, 680.0f, 62.0f);
        d2dTarget_->FillRoundedRectangle(D2D1::RoundedRect(pill, 8.0f, 8.0f), bgBrush_.Get());
        const D2D1_RECT_F textRect = D2D1::RectF(34.0f, 30.0f, 666.0f, 56.0f);
        d2dTarget_->DrawTextW(
            bannerText.c_str(),
            static_cast<UINT32>(bannerText.size()),
            textFormat_.Get(),
            textRect,
            fgBrush_.Get()
        );
    }

    if (drawDiag) {
        wchar_t buf[384]{};
        swprintf_s(
            buf,
            L"Diagnostics [F9]  %.1f FPS | %.2f Mbps | Decode %.2f ms (%s) | Render %.2f ms\n"
            L"CPU %.1f%% | RAM %.0f MB | Dropped %llu | Exit Fullscreen: Esc or Ctrl+Alt+F",
            stats.fps,
            stats.bitrateMbps,
            stats.avgDecodeMs,
            stats.hardwareDecoderActive ? L"DXVA HW" : L"SW Fallback",
            stats.avgRenderMs,
            stats.cpuUsagePercent,
            stats.workingSetMB,
            static_cast<unsigned long long>(stats.framesDroppedQueue)
        );
        const float top = bannerText.empty() ? 20.0f : 72.0f;
        const D2D1_RECT_F box = D2D1::RectF(20.0f, top, 760.0f, top + 60.0f);
        d2dTarget_->FillRoundedRectangle(D2D1::RoundedRect(box, 8.0f, 8.0f), bgBrush_.Get());
        const D2D1_RECT_F tr = D2D1::RectF(32.0f, top + 8.0f, 748.0f, top + 54.0f);
        d2dTarget_->DrawTextW(buf, static_cast<UINT32>(wcslen(buf)), textFormat_.Get(), tr, fgBrush_.Get());
    }

    d2dTarget_->EndDraw();
}

void DisplayRenderer::toggleBorderlessFullscreen(HWND hwnd) {
    if (isFullscreen_) {
        exitBorderlessFullscreen(hwnd);
        return;
    }
    savedWindowStyle_ = GetWindowLongPtrW(hwnd, GWL_STYLE);
    GetWindowPlacement(hwnd, &windowedPlacement_);

    MONITORINFO mi{sizeof(mi)};
    if (GetMonitorInfoW(MonitorFromWindow(hwnd, MONITOR_DEFAULTTOPRIMARY), &mi)) {
        SetWindowLongPtrW(hwnd, GWL_STYLE, savedWindowStyle_ & ~WS_OVERLAPPEDWINDOW);
        SetWindowPos(
            hwnd,
            HWND_TOP,
            mi.rcMonitor.left,
            mi.rcMonitor.top,
            mi.rcMonitor.right - mi.rcMonitor.left,
            mi.rcMonitor.bottom - mi.rcMonitor.top,
            SWP_NOOWNERZORDER | SWP_FRAMECHANGED
        );
        isFullscreen_ = true;
    }
}

void DisplayRenderer::exitBorderlessFullscreen(HWND hwnd) {
    if (!isFullscreen_) return;
    SetWindowLongPtrW(hwnd, GWL_STYLE, savedWindowStyle_);
    SetWindowPlacement(hwnd, &windowedPlacement_);
    SetWindowPos(hwnd, nullptr, 0, 0, 0, 0,
                 SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOOWNERZORDER | SWP_FRAMECHANGED);
    isFullscreen_ = false;
}

bool DisplayRenderer::recoverGraphicsDevice(HWND hwnd) {
    deviceLost_ = false;
    return initialize(hwnd);
}

} // namespace wd
#endif
