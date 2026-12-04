#pragma once

#include <cstdint>
#include <string>

#ifdef _WIN32
#include <windows.h>
#include <windns.h>

namespace wd {

/// Advertises `_wirelessdisplay._tcp.local.` on the local LAN using native Windows 10/11 Win32 DNS-SD
/// (`DnsServiceRegister` in `dnsapi.lib`), requiring zero third-party Bonjour installers.
class MdnsAdvertiser {
public:
    MdnsAdvertiser() = default;
    ~MdnsAdvertiser();

    MdnsAdvertiser(const MdnsAdvertiser&) = delete;
    MdnsAdvertiser& operator=(const MdnsAdvertiser&) = delete;

    bool startAdvertising(
        const std::string& displayName,
        const std::string& shortDeviceId,
        uint16_t tcpPort
    );

    void stopAdvertising();

private:
    static void WINAPI OnRegisterComplete(DWORD status, PVOID context, PDNS_SERVICE_INSTANCE instance);

    PDNS_SERVICE_INSTANCE serviceInstance_ = nullptr;
    DNS_SERVICE_REGISTER_REQUEST request_{};
    DNS_SERVICE_CANCEL cancelHandle_{};
    bool active_ = false;
};

} // namespace wd
#endif
