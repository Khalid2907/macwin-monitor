#pragma once

#ifdef _WIN32
#include <winsock2.h>
#include <windows.h>
#include "Session/ReceiverSessionController.hpp"

namespace wd {

/// Lightweight native Win32 receiver window supporting windowed & borderless fullscreen presentation,
/// explicit pairing approval, trusted-sender revocation, and keyboard shortcuts:
/// - `F11`: Toggle borderless fullscreen
/// - `Esc` or `Ctrl+Alt+F`: Exit fullscreen mode
/// - `F9`: Toggle diagnostics overlay (disabled by default)
class ReceiverMainWindow {
public:
    bool createAndShow(HINSTANCE hInstance, int nCmdShow);
    int runMessageLoop();

private:
    static LRESULT CALLBACK WindowProc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam);
    LRESULT handleMessage(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam);
    static HMENU buildMenuBar();

    HWND hwnd_ = nullptr;
    ReceiverSessionController controller_;
};

} // namespace wd
#endif
