#include "ReceiverMainWindow.hpp"

#ifdef _WIN32
#include <string>

namespace wd {

enum MenuCommandID : UINT {
    IDM_TOGGLE_FULLSCREEN = 1001,
    IDM_EXIT_FULLSCREEN   = 1002,
    IDM_TOGGLE_DIAG       = 1003,
    IDM_REVOKE_TRUST      = 1004,
    IDM_EXIT_APP          = 1005
};

static std::wstring ToWide(const std::string& s) {
    if (s.empty()) return {};
    const int n = MultiByteToWideChar(CP_UTF8, 0, s.c_str(), static_cast<int>(s.size()), nullptr, 0);
    std::wstring w(static_cast<size_t>(n), L'\0');
    MultiByteToWideChar(CP_UTF8, 0, s.c_str(), static_cast<int>(s.size()), w.data(), n);
    return w;
}

HMENU ReceiverMainWindow::buildMenuBar() {
    HMENU bar = CreateMenu();
    HMENU viewMenu = CreatePopupMenu();
    AppendMenuW(viewMenu, MF_STRING, IDM_TOGGLE_FULLSCREEN, L"Toggle Borderless Fullscreen\tF11");
    AppendMenuW(viewMenu, MF_STRING, IDM_EXIT_FULLSCREEN, L"Exit Fullscreen\tEsc / Ctrl+Alt+F");
    AppendMenuW(viewMenu, MF_SEPARATOR, 0, nullptr);
    AppendMenuW(viewMenu, MF_STRING, IDM_TOGGLE_DIAG, L"Toggle Diagnostics Overlay\tF9");
    AppendMenuW(viewMenu, MF_SEPARATOR, 0, nullptr);
    AppendMenuW(viewMenu, MF_STRING, IDM_EXIT_APP, L"Quit");

    HMENU secMenu = CreatePopupMenu();
    AppendMenuW(secMenu, MF_STRING, IDM_REVOKE_TRUST, L"Revoke All Trusted MacBooks…");

    AppendMenuW(bar, MF_POPUP, reinterpret_cast<UINT_PTR>(viewMenu), L"&View");
    AppendMenuW(bar, MF_POPUP, reinterpret_cast<UINT_PTR>(secMenu), L"&Security");
    return bar;
}

bool ReceiverMainWindow::createAndShow(HINSTANCE hInstance, int nCmdShow) {
    const wchar_t* kClassName = L"WirelessDisplayReceiverWndClass";

    WNDCLASSEXW wc{};
    wc.cbSize = sizeof(wc);
    wc.style = CS_HREDRAW | CS_VREDRAW;
    wc.lpfnWndProc = &ReceiverMainWindow::WindowProc;
    wc.hInstance = hInstance;
    wc.hCursor = LoadCursor(nullptr, IDC_ARROW);
    wc.hbrBackground = reinterpret_cast<HBRUSH>(GetStockObject(BLACK_BRUSH));
    wc.lpszClassName = kClassName;
    RegisterClassExW(&wc);

    hwnd_ = CreateWindowExW(
        0,
        kClassName,
        L"Wireless Extended Display — Receiver",
        WS_OVERLAPPEDWINDOW,
        CW_USEDEFAULT, CW_USEDEFAULT, 1280, 720,
        nullptr,
        buildMenuBar(),
        hInstance,
        this
    );
    if (!hwnd_) return false;

    controller_.onApprovePairingPrompt = [this](const std::string& senderName, const std::string& activePin) -> bool {
        const std::wstring text =
            L"MacBook \"" + ToWide(senderName) + L"\" is requesting extended-display pairing.\n\n"
            L"Verify & enter this 6-digit PIN on your MacBook:\n\n    " + ToWide(activePin) + L"\n\n"
            L"Click OK to allow pairing or Cancel to reject.";
        const int res = MessageBoxW(
            hwnd_,
            text.c_str(),
            L"Approve Wireless Display Pairing",
            MB_OKCANCEL | MB_ICONINFORMATION | MB_SETFOREGROUND
        );
        return res == IDOK;
    };

    if (!controller_.start(hwnd_)) {
        MessageBoxW(hwnd_, L"Failed to initialize Direct3D 11 or local signaling port.", L"Initialization Error", MB_ICONERROR);
        return false;
    }

    const std::wstring title = L"Wireless Extended Display — " + ToWide(controller_.deviceDisplayName()) +
                               L" [ID: " + ToWide(controller_.shortDeviceId()) + L"]";
    SetWindowTextW(hwnd_, title.c_str());

    ShowWindow(hwnd_, nCmdShow);
    UpdateWindow(hwnd_);
    return true;
}

int ReceiverMainWindow::runMessageLoop() {
    MSG msg{};
    while (GetMessageW(&msg, nullptr, 0, 0) > 0) {
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }
    return static_cast<int>(msg.wParam);
}

LRESULT CALLBACK ReceiverMainWindow::WindowProc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam) {
    ReceiverMainWindow* self = nullptr;
    if (msg == WM_NCCREATE) {
        auto* cs = reinterpret_cast<CREATESTRUCTW*>(lParam);
        self = static_cast<ReceiverMainWindow*>(cs->lpCreateParams);
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(self));
    } else {
        self = reinterpret_cast<ReceiverMainWindow*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
    }
    if (self) {
        return self->handleMessage(hwnd, msg, wParam, lParam);
    }
    return DefWindowProcW(hwnd, msg, wParam, lParam);
}

LRESULT ReceiverMainWindow::handleMessage(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam) {
    switch (msg) {
    case WM_SIZE:
        if (wParam != SIZE_MINIMIZED) {
            controller_.onWindowResized(LOWORD(lParam), HIWORD(lParam));
        }
        return 0;

    case WM_KEYDOWN:
        if (wParam == VK_F11) {
            controller_.toggleFullscreen(hwnd);
            return 0;
        }
        if (wParam == VK_ESCAPE) {
            controller_.exitFullscreen(hwnd);
            return 0;
        }
        if (wParam == VK_F9) {
            controller_.toggleDiagnosticsOverlay();
            return 0;
        }
        if (wParam == 'F' && (GetKeyState(VK_CONTROL) & 0x8000) && (GetKeyState(VK_MENU) & 0x8000)) {
            controller_.exitFullscreen(hwnd);
            return 0;
        }
        break;

    case WM_COMMAND:
        switch (LOWORD(wParam)) {
        case IDM_TOGGLE_FULLSCREEN:
            controller_.toggleFullscreen(hwnd);
            return 0;
        case IDM_EXIT_FULLSCREEN:
            controller_.exitFullscreen(hwnd);
            return 0;
        case IDM_TOGGLE_DIAG:
            controller_.toggleDiagnosticsOverlay();
            return 0;
        case IDM_REVOKE_TRUST:
            controller_.revokeTrustedMacBooks();
            return 0;
        case IDM_EXIT_APP:
            DestroyWindow(hwnd);
            return 0;
        }
        break;

    case WM_DESTROY:
        controller_.stop();
        PostQuitMessage(0);
        return 0;
    }

    return DefWindowProcW(hwnd, msg, wParam, lParam);
}

} // namespace wd
#endif
