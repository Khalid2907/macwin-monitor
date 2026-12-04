cmake_minimum_required(VERSION 3.24)
project(WirelessDisplayReceiver VERSION 1.0.0 LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

option(WD_BUILD_TESTS "Build cross-platform receiver unit tests" ON)

include(FetchContent)

# Pin nlohmann/json v3.11.3 (MIT License)
FetchContent_Declare(
    nlohmann_json
    GIT_REPOSITORY https://github.com/nlohmann/json.git
    GIT_TAG        9cca280a4d0ccf0c08f47a99aa71d1b0e52f8d03 # v3.11.3
    GIT_SHALLOW    FALSE
)

# Pin paullouisageneau/libdatachannel v0.25.0 (MPL-2.0 License)
set(NO_WEBSOCKET ON CACHE BOOL "Disable WebSocket in libdatachannel" FORCE)
set(NO_EXAMPLES  ON CACHE BOOL "Disable examples in libdatachannel" FORCE)
set(NO_TESTS     ON CACHE BOOL "Disable libdatachannel internal tests" FORCE)
FetchContent_Declare(
    libdatachannel
    GIT_REPOSITORY https://github.com/paullouisageneau/libdatachannel.git
    GIT_TAG        af4d275e6a61ba3da7ed83dec8d2edb63f51a2bc # v0.25.0
    GIT_SUBMODULES_RECURSE TRUE
)

if(WIN32)
    find_package(OpenSSL REQUIRED)
    FetchContent_MakeAvailable(nlohmann_json libdatachannel)

    add_executable(WirelessDisplayReceiver WIN32
        Application/WinMain.cpp
        Diagnostics/HardwareCapabilityDetector.cpp
        Diagnostics/ReceiverDiagnostics.cpp
        Decoding/HardwareVideoDecoder.cpp
        Rendering/DisplayRenderer.cpp
        Networking/MdnsAdvertiser.cpp
        Networking/WebRTCReceiver.cpp
        Security/WindowsTrustAndCrypto.cpp
        Session/ReceiverSessionController.cpp
        UI/ReceiverMainWindow.cpp
    )

    target_include_directories(WirelessDisplayReceiver PRIVATE
        ${CMAKE_CURRENT_SOURCE_DIR}
        ${CMAKE_CURRENT_SOURCE_DIR}/../../shared/protocol
    )

    target_compile_definitions(WirelessDisplayReceiver PRIVATE
        UNICODE
        _UNICODE
        WIN32_LEAN_AND_MEAN
        NOMINMAX
        _WIN32_WINNT=0x0A00
    )

    if(MSVC)
        target_compile_options(WirelessDisplayReceiver PRIVATE /W4 /MP /permissive- /EHsc)
    endif()

    target_link_libraries(WirelessDisplayReceiver PRIVATE
        LibDataChannel::LibDataChannelStatic
        nlohmann_json::nlohmann_json
        OpenSSL::Crypto
        OpenSSL::SSL
        d3d11
        dxgi
        dxguid
        d2d1
        dwrite
        dwmapi
        mf
        mfplat
        mfuuid
        wmcodecdspuuid
        strmiids
        ws2_32
        dnsapi
        bcrypt
        crypt32
        advapi32
        avrt
        psapi
    )

    add_custom_command(TARGET WirelessDisplayReceiver POST_BUILD
        COMMAND ${CMAKE_COMMAND} -E copy_if_different
            "${CMAKE_CURRENT_SOURCE_DIR}/../../scripts/setup_windows_firewall.ps1"
            $<TARGET_RUNTIME_DLLS:WirelessDisplayReceiver>
            "$<TARGET_FILE_DIR:WirelessDisplayReceiver>"
        COMMAND_EXPAND_LISTS
    )
endif()

if(WD_BUILD_TESTS)
    enable_testing()
    add_executable(wd_receiver_queue_tests
        ../../tests/network-resilience/BoundedFrameQueueTests.cpp
    )
    target_include_directories(wd_receiver_queue_tests PRIVATE
        ${CMAKE_CURRENT_SOURCE_DIR}
        ${CMAKE_CURRENT_SOURCE_DIR}/../../shared/protocol
    )
    add_test(NAME ReceiverBoundedQueueTests COMMAND wd_receiver_queue_tests)

    add_executable(wd_security_vector_tests
        ../../tests/security/CryptoTestVectorsCheck.cpp
    )
    target_include_directories(wd_security_vector_tests PRIVATE
        ${CMAKE_CURRENT_SOURCE_DIR}/../../shared/protocol
    )
    add_test(NAME SecurityVectorTests COMMAND wd_security_vector_tests)
endif()
