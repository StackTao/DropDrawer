#ifndef RUNNER_TOAST_H_
#define RUNNER_TOAST_H_

#include <functional>
#include <string>

namespace toast {

// The app ID toasts are shown under. The installer registers it (Start menu
// shortcut and HKCU\Software\Classes\AppUserModelId); change both together.
inline constexpr wchar_t kAppId[] = L"DropDrawer.Desktop";

// Shows a Windows toast. `on_click` runs on a background thread when the user
// clicks it. False when Windows can't show one (no registered app ID, older
// Windows, notifications turned off for the app): the caller falls back.
bool Show(const std::wstring& title, const std::wstring& body,
          std::function<void()> on_click);

// The XML for a toast with `title` and `body`, escaped (for tests and Show).
std::wstring Xml(const std::wstring& title, const std::wstring& body);

}  // namespace toast

#endif  // RUNNER_TOAST_H_
