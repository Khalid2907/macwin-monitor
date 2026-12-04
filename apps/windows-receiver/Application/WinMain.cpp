#ifdef _WIN32
#include <winsock2.h>
#include <windows.h>
#include <objbase.h>
#include "UI/ReceiverMainWindow.hpp"

namespace {

struct ScopedComAndWinsock {
    bool ok = false;
    ScopedComAndWinsock() {
        HRESULT hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
        WSADATA wsa{};
        if (SUCCEEDED(hr) && WSAStartup(MAKEWORD(2, 2), &wsa) == 0) {
            ok = true;
        }
    }
    ~ScopedComAndWinsock() {
        WSACleanup();
        CoUninitialize();
    }
};

} // namespace

int WINAPI wWinMain(HINSTANCE hInstance, HINSTANCE, PWSTR, int nCmdShow) {
    // Ensure crisp native 1:1 pixel presentation without Windows bitmap DPI blurring
    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);

    ScopedComAndWinsock runtime;
    if (!runtime.ok) {
        MessageBoxW(nullptr, L"Failed to initialize COM or Winsock2.", L"Fatal Error", MB_ICONERROR);
        return 1;
    }

    wd::ReceiverMainWindow mainWindow;
    if (!mainWindow.createAndShow(hInstance, nCmdShow)) {
        return 1;
    }
    return mainWindow.runMessageLoop();
}
#endif
