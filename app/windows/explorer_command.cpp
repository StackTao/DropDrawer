#include <windows.h>
#include <shobjidl.h>
#include <shlwapi.h>
#include <wrl.h>

#include <memory>
#include <string>

using namespace Microsoft::WRL;
extern "C" IMAGE_DOS_HEADER __ImageBase;

// Explorer runs this class in a COM surrogate. Deliver the selection through
// the same --add path as Send To, without involving a command interpreter.
class __declspec(uuid("49BB4F2C-6E83-4E42-B3C3-7C4D0EE7B75A")) DrawerCommand final
    : public RuntimeClass<RuntimeClassFlags<ClassicCom>, IExplorerCommand> {
 public:
  IFACEMETHODIMP GetTitle(IShellItemArray*, LPWSTR* title) override {
    return SHStrDupW(L"DropDrawer", title);
  }
  IFACEMETHODIMP GetIcon(IShellItemArray*, LPWSTR* icon) override {
    *icon = nullptr;
    return E_NOTIMPL;
  }
  IFACEMETHODIMP GetToolTip(IShellItemArray*, LPWSTR* tip) override {
    *tip = nullptr;
    return E_NOTIMPL;
  }
  IFACEMETHODIMP GetCanonicalName(GUID* name) override {
    *name = __uuidof(DrawerCommand);
    return S_OK;
  }
  IFACEMETHODIMP GetState(IShellItemArray* items, BOOL, EXPCMDSTATE* state) override {
    *state = items ? ECS_ENABLED : ECS_HIDDEN;
    return S_OK;
  }
  IFACEMETHODIMP GetFlags(EXPCMDFLAGS* flags) override {
    *flags = ECF_DEFAULT;
    return S_OK;
  }
  IFACEMETHODIMP EnumSubCommands(IEnumExplorerCommand** commands) override {
    *commands = nullptr;
    return E_NOTIMPL;
  }
  IFACEMETHODIMP Invoke(IShellItemArray* items, IBindCtx*) override try {
    DWORD count = 0;
    if (!items || FAILED(items->GetCount(&count)) || !count) return E_INVALIDARG;
    std::wstring exe(32768, L'\0');
    DWORD length = GetModuleFileNameW(reinterpret_cast<HMODULE>(&__ImageBase),
                                      exe.data(), static_cast<DWORD>(exe.size()));
    if (!length || length >= exe.size()) return HRESULT_FROM_WIN32(GetLastError());
    const auto separator = exe.rfind(L'\\', length);
    if (separator == std::wstring::npos) return E_UNEXPECTED;
    exe.resize(separator + 1);
    exe += L"dropdrawer_app.exe";
    std::wstring args = L"\"" + exe + L"\" --add";
    for (DWORD i = 0; i < count; ++i) {
      ComPtr<IShellItem> item;
      HRESULT hr = items->GetItemAt(i, &item);
      if (FAILED(hr)) return hr;
      PWSTR raw = nullptr;
      hr = item->GetDisplayName(SIGDN_FILESYSPATH, &raw);
      if (FAILED(hr)) return hr;
      std::unique_ptr<wchar_t, decltype(&CoTaskMemFree)> path(raw, CoTaskMemFree);
      if (wcschr(raw, L'"')) return E_INVALIDARG;
      args += L" \"";
      args += raw;
      // The backslashes before a closing quote must be doubled.
      for (size_t n = wcslen(raw); n > 0 && raw[n - 1] == L'\\'; --n) {
        args += L'\\';
      }
      args += L'"';
      if (args.size() >= 32767) return HRESULT_FROM_WIN32(ERROR_FILENAME_EXCED_RANGE);
    }
    STARTUPINFOW startup{};
    startup.cb = sizeof(startup);
    PROCESS_INFORMATION process{};
    if (!CreateProcessW(exe.c_str(), args.data(), nullptr, nullptr, FALSE, 0,
                        nullptr, nullptr, &startup, &process)) {
      return HRESULT_FROM_WIN32(GetLastError());
    }
    CloseHandle(process.hThread);
    CloseHandle(process.hProcess);
    return S_OK;
  } catch (const std::bad_alloc&) {
    return E_OUTOFMEMORY;
  }
};

CoCreatableClass(DrawerCommand);

extern "C" __declspec(dllexport) HRESULT WINAPI DllGetClassObject(
    REFCLSID clsid, REFIID iid, void** object) {
  return Module<InProc>::GetModule().GetClassObject(clsid, iid, object);
}

extern "C" __declspec(dllexport) HRESULT WINAPI DllCanUnloadNow() {
  return Module<InProc>::GetModule().Terminate() ? S_OK : S_FALSE;
}
