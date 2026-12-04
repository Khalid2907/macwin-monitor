#include "MdnsAdvertiser.hpp"

#ifdef _WIN32
#include <vector>

namespace wd {

static std::wstring Utf8ToWide(const std::string& s) {
    if (s.empty()) return {};
    const int n = MultiByteToWideChar(CP_UTF8, 0, s.c_str(), static_cast<int>(s.size()), nullptr, 0);
    std::wstring w(static_cast<size_t>(n), L'\0');
    MultiByteToWideChar(CP_UTF8, 0, s.c_str(), static_cast<int>(s.size()), w.data(), n);
    return w;
}

MdnsAdvertiser::~MdnsAdvertiser() {
    stopAdvertising();
}

void WINAPI MdnsAdvertiser::OnRegisterComplete(DWORD, PVOID, PDNS_SERVICE_INSTANCE instance) {
    if (instance) {
        DnsServiceFreeInstance(instance);
    }
}

bool MdnsAdvertiser::startAdvertising(
    const std::string& displayName,
    const std::string& shortDeviceId,
    uint16_t tcpPort
) {
    stopAdvertising();

    wchar_t computerHost[MAX_COMPUTERNAME_LENGTH + 32]{};
    DWORD hostLen = MAX_COMPUTERNAME_LENGTH + 1;
    if (!GetComputerNameW(computerHost, &hostLen)) {
        wcscpy_s(computerHost, L"windows-receiver");
    }
    const std::wstring fullInstanceName = Utf8ToWide(displayName) + L"._wirelessdisplay._tcp.local";
    const std::wstring hostLocal = std::wstring(computerHost) + L".local";

    const std::wstring kVer = L"v", vVer = L"1";
    const std::wstring kId = L"id", vId = Utf8ToWide(shortDeviceId);
    const std::wstring kName = L"name", vName = Utf8ToWide(displayName);
    const std::wstring kCap = L"cap", vCap = L"h264";

    PCWSTR keys[4] = {kVer.c_str(), kId.c_str(), kName.c_str(), kCap.c_str()};
    PCWSTR vals[4] = {vVer.c_str(), vId.c_str(), vName.c_str(), vCap.c_str()};

    serviceInstance_ = DnsServiceConstructInstance(
        fullInstanceName.c_str(),
        hostLocal.c_str(),
        nullptr,
        nullptr,
        tcpPort,
        0,
        0,
        4,
        keys,
        vals
    );
    if (!serviceInstance_) return false;

    ZeroMemory(&request_, sizeof(request_));
    ZeroMemory(&cancelHandle_, sizeof(cancelHandle_));
    request_.Version = DNS_QUERY_REQUEST_VERSION1;
    request_.InterfaceIndex = 0;
    request_.pServiceInstance = serviceInstance_;
    request_.pRegisterCompletionCallback = &MdnsAdvertiser::OnRegisterComplete;
    request_.pQueryContext = this;
    request_.unicastEnabled = FALSE;

    const DWORD status = DnsServiceRegister(&request_, &cancelHandle_);
    if (status == DNS_REQUEST_PENDING || status == ERROR_SUCCESS) {
        active_ = true;
        return true;
    }

    DnsServiceFreeInstance(serviceInstance_);
    serviceInstance_ = nullptr;
    return false;
}

void MdnsAdvertiser::stopAdvertising() {
    if (active_ && serviceInstance_) {
        DnsServiceDeRegister(&request_, nullptr);
        DnsServiceFreeInstance(serviceInstance_);
        serviceInstance_ = nullptr;
        active_ = false;
    }
}

} // namespace wd
#endif
