#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>
#include <shellapi.h>
#include <ole2.h>

#include <algorithm>
#include <filesystem>
#include <string>

#include "flutter_window.h"
#include "utils.h"

namespace {

// The paths after `--add`, each followed by a NUL, for WM_COPYDATA.
std::wstring OpenFilesPayload() {
  int argc = 0;
  wchar_t** argv = ::CommandLineToArgvW(::GetCommandLineW(), &argc);
  if (!argv) return {};
  std::wstring payload;
  bool adding = false;
  for (int i = 1; i < argc; ++i) {
    const std::wstring arg(argv[i]);
    if (arg == L"--add") {
      adding = true;
    } else if (arg.rfind(L"--", 0) == 0) {
      adding = false;
    } else if (adding && !arg.empty()) {
      payload += arg;
      payload.push_back(L'\0');
    }
  }
  ::LocalFree(argv);
  return payload;
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  HANDLE instance_guard = CreateMutexW(nullptr, FALSE, L"Local\\DropDrawer");
  if (!instance_guard) return EXIT_FAILURE;
  if (GetLastError() == ERROR_ALREADY_EXISTS) {
    std::wstring files = OpenFilesPayload();
    HWND existing = FindWindowW(L"FLUTTER_RUNNER_WIN32_WINDOW", kDropDrawerTitle);
    // Selecting several files and choosing the right-click entry starts one
    // process each; the first may still be creating its window.
    for (int i = 0; !existing && !files.empty() && i < 50; ++i) {
      Sleep(100);
      existing = FindWindowW(L"FLUTTER_RUNNER_WIN32_WINDOW", kDropDrawerTitle);
    }
    if (existing) {
      DWORD owner = 0;
      GetWindowThreadProcessId(existing, &owner);
      if (owner) AllowSetForegroundWindow(owner);
      if (!files.empty()) {
        COPYDATASTRUCT data{kOpenFilesCopyData,
                            static_cast<DWORD>(files.size() * sizeof(wchar_t)),
                            files.data()};
        SendMessageTimeoutW(existing, WM_COPYDATA, 0,
                            reinterpret_cast<LPARAM>(&data), SMTO_ABORTIFHUNG,
                            5000, nullptr);
      } else {
        PostMessageW(existing, kActivateDrawerMessage, 0, 0);
      }
    }
    CloseHandle(instance_guard);
    return EXIT_SUCCESS;
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  const HRESULT ole = ::OleInitialize(nullptr);
  if (FAILED(ole)) {
    CloseHandle(instance_guard);
    return EXIT_FAILURE;
  }

  const std::filesystem::path exe(GetExecutablePath());
  if (exe.empty()) {
    ::OleUninitialize();
    CloseHandle(instance_guard);
    return EXIT_FAILURE;
  }
  flutter::DartProject project((exe.parent_path() / L"data").wstring());

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  const bool background =
      std::find(command_line_arguments.begin(), command_line_arguments.end(),
                "--background") != command_line_arguments.end();
  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project, background);
  Win32Window::Point origin(120, 80);
  Win32Window::Size size(460, 680);
  if (!window.Create(kDropDrawerTitle, origin, size)) {
    ::OleUninitialize();
    CloseHandle(instance_guard);
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0) > 0) {
    if (window.HandleKeyboardMessage(msg)) continue;
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::OleUninitialize();
  CloseHandle(instance_guard);
  return EXIT_SUCCESS;
}
