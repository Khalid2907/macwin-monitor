#include "HardwareVideoDecoder.hpp"

#ifdef _WIN32
#include <codecapi.h>
#include <mferror.h>
#include <wmcodecdsp.h>

using Microsoft::WRL::ComPtr;

namespace wd {

static double ElapsedMilliseconds(LARGE_INTEGER start, LARGE_INTEGER end, LARGE_INTEGER freq) {
    return (static_cast<double>(end.QuadPart - start.QuadPart) * 1000.0) / static_cast<double>(freq.QuadPart);
}

HardwareVideoDecoder::~HardwareVideoDecoder() {
    shutdown();
}

bool HardwareVideoDecoder::initialize(
    ID3D11Device* d3dDevice,
    IMFDXGIDeviceManager* dxgiManager,
    uint32_t initialWidth,
    uint32_t initialHeight,
    bool preferHardwareDXVA
) {
    shutdown();
    if (!d3dDevice) return false;

    if (SUCCEEDED(MFStartup(MF_VERSION, MFSTARTUP_LITE))) {
        mfStarted_ = true;
    } else {
        return false;
    }

    d3dDevice_ = d3dDevice;
    d3dDevice_->GetImmediateContext(&d3dContext_);
    dxgiManager_ = dxgiManager;
    configuredWidth_ = initialWidth > 0 ? initialWidth : 1920;
    configuredHeight_ = initialHeight > 0 ? initialHeight : 1080;

    HRESULT hr = CoCreateInstance(
        CLSID_CMSH264DecoderMFT,
        nullptr,
        CLSCTX_INPROC_SERVER,
        IID_PPV_ARGS(&decoderMft_)
    );
    if (FAILED(hr) || !decoderMft_) {
        return false;
    }

    // Enable Microsoft H.264 low-latency mode (MUST use VT_UI4 per Microsoft CodecAPI specification!)
    ComPtr<ICodecAPI> codecApi;
    if (SUCCEEDED(decoderMft_.As(&codecApi)) && codecApi) {
        VARIANT var{};
        VariantInit(&var);
        var.vt = VT_UI4;
        var.ulVal = 1;
        codecApi->SetValue(&CODECAPI_AVLowLatencyMode, &var);
        VariantClear(&var);
    }

    ComPtr<IMFAttributes> mftAttrs;
    if (SUCCEEDED(decoderMft_->GetAttributes(&mftAttrs)) && mftAttrs) {
        mftAttrs->SetUINT32(MF_LOW_LATENCY, TRUE);
    }

    // Attach shared IMFDXGIDeviceManager for zero-copy GPU NV12 texture output
    dxvaActive_ = false;
    if (preferHardwareDXVA && dxgiManager_) {
        UINT d3dAware = 0;
        if (mftAttrs) {
            mftAttrs->GetUINT32(MF_SA_D3D11_AWARE, &d3dAware);
        }
        if (d3dAware != 0) {
            hr = decoderMft_->ProcessMessage(
                MFT_MESSAGE_SET_D3D_MANAGER,
                reinterpret_cast<ULONG_PTR>(dxgiManager_.Get())
            );
            if (SUCCEEDED(hr)) {
                dxvaActive_ = true;
            }
        }
    }

    if (!configureMediaTypes(configuredWidth_, configuredHeight_)) {
        if (dxvaActive_) {
            // Controlled fallback to software MFT if driver rejected D3D11 manager
            decoderMft_->ProcessMessage(MFT_MESSAGE_SET_D3D_MANAGER, 0);
            dxvaActive_ = false;
            if (!configureMediaTypes(configuredWidth_, configuredHeight_)) {
                return false;
            }
        } else {
            return false;
        }
    }

    decoderMft_->ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0);
    decoderMft_->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0);
    return true;
}

void HardwareVideoDecoder::shutdown() {
    if (decoderMft_) {
        decoderMft_->ProcessMessage(MFT_MESSAGE_NOTIFY_END_OF_STREAM, 0);
        decoderMft_->ProcessMessage(MFT_MESSAGE_COMMAND_FLUSH, 0);
        decoderMft_->ProcessMessage(MFT_MESSAGE_SET_D3D_MANAGER, 0);
        decoderMft_.Reset();
    }
    swUploadTexture_.Reset();
    dxgiManager_.Reset();
    d3dContext_.Reset();
    d3dDevice_.Reset();
    dxvaActive_ = false;
    if (mfStarted_) {
        MFShutdown();
        mfStarted_ = false;
    }
}

bool HardwareVideoDecoder::configureMediaTypes(uint32_t width, uint32_t height) {
    ComPtr<IMFMediaType> inputType;
    if (FAILED(MFCreateMediaType(&inputType))) return false;
    inputType->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
    inputType->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_H264);
    MFSetAttributeSize(inputType.Get(), MF_MT_FRAME_SIZE, width, height);
    inputType->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
    MFSetAttributeRatio(inputType.Get(), MF_MT_PIXEL_ASPECT_RATIO, 1, 1);

    if (FAILED(decoderMft_->SetInputType(0, inputType.Get(), 0))) {
        return false;
    }
    return negotiateOutputType();
}

bool HardwareVideoDecoder::negotiateOutputType() {
    for (DWORD idx = 0;; ++idx) {
        ComPtr<IMFMediaType> candidate;
        HRESULT hr = decoderMft_->GetOutputAvailableType(0, idx, &candidate);
        if (hr == MF_E_NO_MORE_TYPES || FAILED(hr)) {
            break;
        }
        GUID subtype{};
        if (SUCCEEDED(candidate->GetGUID(MF_MT_SUBTYPE, &subtype)) && subtype == MFVideoFormat_NV12) {
            if (SUCCEEDED(decoderMft_->SetOutputType(0, candidate.Get(), 0))) {
                UINT32 w = 0, h = 0;
                if (SUCCEEDED(MFGetAttributeSize(candidate.Get(), MF_MT_FRAME_SIZE, &w, &h)) && w > 0 && h > 0) {
                    configuredWidth_ = w;
                    configuredHeight_ = h;
                }
                MFT_OUTPUT_STREAM_INFO streamInfo{};
                if (SUCCEEDED(decoderMft_->GetOutputStreamInfo(0, &streamInfo))) {
                    allocatorProvidedByMft_ = (streamInfo.dwFlags &
                        (MFT_OUTPUT_STREAM_PROVIDES_SAMPLES | MFT_OUTPUT_STREAM_CAN_PROVIDE_SAMPLES)) != 0;
                }
                swUploadTexture_.Reset();
                return true;
            }
        }
    }
    return false;
}

void HardwareVideoDecoder::flush() {
    if (decoderMft_) {
        decoderMft_->ProcessMessage(MFT_MESSAGE_COMMAND_FLUSH, 0);
        decoderMft_->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0);
    }
}

bool HardwareVideoDecoder::decodeAccessUnit(
    const uint8_t* annexBBytes,
    size_t byteLen,
    uint64_t timestampUs,
    const std::function<void(const DecodedGpuFrame&)>& onFrame
) {
    if (!decoderMft_ || !annexBBytes || byteLen == 0) return false;

    LARGE_INTEGER freq{}, tStart{}, tEnd{};
    QueryPerformanceFrequency(&freq);
    QueryPerformanceCounter(&tStart);

    ComPtr<IMFMediaBuffer> inBuf;
    if (FAILED(MFCreateMemoryBuffer(static_cast<DWORD>(byteLen), &inBuf))) return false;

    BYTE* dst = nullptr;
    if (FAILED(inBuf->Lock(&dst, nullptr, nullptr))) return false;
    memcpy(dst, annexBBytes, byteLen);
    inBuf->Unlock();
    inBuf->SetCurrentLength(static_cast<DWORD>(byteLen));

    ComPtr<IMFSample> inSample;
    if (FAILED(MFCreateSample(&inSample))) return false;
    inSample->AddBuffer(inBuf.Get());
    inSample->SetSampleTime(static_cast<LONGLONG>(timestampUs * 10ULL)); // 100-ns units

    HRESULT inHr = decoderMft_->ProcessInput(0, inSample.Get(), 0);
    if (FAILED(inHr) && inHr != MF_E_NOTACCEPTING) {
        return false;
    }

    // Drain all immediately available decoded frames
    for (;;) {
        MFT_OUTPUT_DATA_BUFFER outData{};
        ComPtr<IMFSample> cpuFallbackSample;

        if (!allocatorProvidedByMft_) {
            MFT_OUTPUT_STREAM_INFO info{};
            decoderMft_->GetOutputStreamInfo(0, &info);
            ComPtr<IMFMediaBuffer> outMemBuf;
            const DWORD allocBytes = info.cbSize > 0 ? info.cbSize : (configuredWidth_ * configuredHeight_ * 2);
            if (FAILED(MFCreateMemoryBuffer(allocBytes, &outMemBuf))) break;
            if (FAILED(MFCreateSample(&cpuFallbackSample))) break;
            cpuFallbackSample->AddBuffer(outMemBuf.Get());
            outData.pSample = cpuFallbackSample.Get();
        }

        DWORD status = 0;
        HRESULT outHr = decoderMft_->ProcessOutput(0, 1, &outData, &status);
        if (outData.pEvents) {
            outData.pEvents->Release();
            outData.pEvents = nullptr;
        }

        if (outHr == MF_E_TRANSFORM_NEED_MORE_INPUT) {
            break;
        }
        if (outHr == MF_E_TRANSFORM_STREAM_CHANGE) {
            if (!negotiateOutputType()) {
                return false;
            }
            continue;
        }
        if (FAILED(outHr)) {
            if (allocatorProvidedByMft_ && outData.pSample) outData.pSample->Release();
            return false;
        }

        ComPtr<IMFSample> outSample;
        if (allocatorProvidedByMft_) {
            outSample.Attach(outData.pSample);
        } else {
            outSample = cpuFallbackSample;
        }

        if (outSample) {
            ComPtr<IMFMediaBuffer> mediaBuffer;
            if (SUCCEEDED(outSample->GetBufferByIndex(0, &mediaBuffer)) && mediaBuffer) {
                QueryPerformanceCounter(&tEnd);
                DecodedGpuFrame frame{};
                frame.width = configuredWidth_;
                frame.height = configuredHeight_;
                frame.decodeDurationMs = ElapsedMilliseconds(tStart, tEnd, freq);

                ComPtr<IMFDXGIBuffer> dxgiBuffer;
                if (dxvaActive_ && SUCCEEDED(mediaBuffer.As(&dxgiBuffer)) && dxgiBuffer) {
                    ComPtr<ID3D11Texture2D> gpuTex;
                    UINT subIdx = 0;
                    if (SUCCEEDED(dxgiBuffer->GetResource(IID_PPV_ARGS(&gpuTex))) &&
                        SUCCEEDED(dxgiBuffer->GetSubresourceIndex(&subIdx))) {
                        frame.texture = gpuTex;
                        frame.subresourceIndex = subIdx;
                        frame.hardwareAccelerated = true;
                        if (onFrame) onFrame(frame);
                    }
                } else if (extractSoftwareBufferToTexture(mediaBuffer.Get(), frame)) {
                    frame.hardwareAccelerated = false;
                    if (onFrame) onFrame(frame);
                }
            }
        }
    }

    return true;
}

bool HardwareVideoDecoder::extractSoftwareBufferToTexture(IMFMediaBuffer* mediaBuf, DecodedGpuFrame& outFrame) {
    if (!d3dDevice_ || !d3dContext_ || !mediaBuf) return false;

    if (!swUploadTexture_) {
        D3D11_TEXTURE2D_DESC desc{};
        desc.Width = configuredWidth_;
        desc.Height = configuredHeight_;
        desc.MipLevels = 1;
        desc.ArraySize = 1;
        desc.Format = DXGI_FORMAT_NV12;
        desc.SampleDesc.Count = 1;
        desc.Usage = D3D11_USAGE_DEFAULT;
        desc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
        if (FAILED(d3dDevice_->CreateTexture2D(&desc, nullptr, &swUploadTexture_))) {
            return false;
        }
    }

    BYTE* rawPtr = nullptr;
    DWORD curLen = 0;
    if (FAILED(mediaBuf->Lock(&rawPtr, nullptr, &curLen))) return false;

    const size_t expectedMin = static_cast<size_t>(configuredWidth_) * configuredHeight_ * 3 / 2;
    if (curLen >= expectedMin) {
        d3dContext_->UpdateSubresource(swUploadTexture_.Get(), 0, nullptr, rawPtr, configuredWidth_, 0);
        outFrame.texture = swUploadTexture_;
        outFrame.subresourceIndex = 0;
        mediaBuf->Unlock();
        return true;
    }

    mediaBuf->Unlock();
    return false;
}

} // namespace wd
#endif
