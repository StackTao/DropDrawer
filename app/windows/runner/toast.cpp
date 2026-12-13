#include "toast.h"

// Plain COM against the Windows Runtime ABI (the same calls as Microsoft's
// desktop toast sample), not C++/WinRT: the runner builds as C++17 without
// exceptions in the standard library, and every failure here is a return
// value that falls back to a tray balloon.
#include <windows.h>
#include <roapi.h>
#include <windows.data.xml.dom.h>
#include <windows.ui.notifications.h>
#include <wrl/client.h>
#include <wrl/event.h>
#include <wrl/wrappers/corewrappers.h>

#include <deque>

namespace toast {
namespace {

using ABI::Windows::Data::Xml::Dom::IXmlDocument;
using ABI::Windows::Data::Xml::Dom::IXmlDocumentIO;
using ABI::Windows::UI::Notifications::IToastNotification;
using ABI::Windows::UI::Notifications::IToastNotificationFactory;
using ABI::Windows::UI::Notifications::IToastNotificationManagerStatics;
using ABI::Windows::UI::Notifications::IToastNotifier;
using ABI::Windows::UI::Notifications::NotificationSetting;
using ABI::Windows::UI::Notifications::ToastNotification;
using Microsoft::WRL::ComPtr;
using Microsoft::WRL::Wrappers::HString;
using Microsoft::WRL::Wrappers::HStringReference;
using ActivatedHandler =
    ABI::Windows::Foundation::ITypedEventHandler<ToastNotification*, IInspectable*>;

std::wstring Escape(const std::wstring& text) {
  std::wstring out;
  out.reserve(text.size());
  for (const wchar_t c : text) {
    switch (c) {
      case L'&': out += L"&amp;"; break;
      case L'<': out += L"&lt;"; break;
      case L'>': out += L"&gt;"; break;
      case L'"': out += L"&quot;"; break;
      case L'\'': out += L"&apos;"; break;
      default: out += c;
    }
  }
  return out;
}

// A toast's Activated handler lives as long as the toast object; keep the
// last few so clicking an older one still opens the drawer.
std::deque<ComPtr<IToastNotification>>& Recent() {
  static std::deque<ComPtr<IToastNotification>> recent;
  return recent;
}

ComPtr<IXmlDocument> Document(const std::wstring& xml) {
  ComPtr<IInspectable> instance;
  if (FAILED(RoActivateInstance(
          HStringReference(RuntimeClass_Windows_Data_Xml_Dom_XmlDocument).Get(), &instance))) {
    return nullptr;
  }
  ComPtr<IXmlDocumentIO> io;
  HString text;
  ComPtr<IXmlDocument> doc;
  if (FAILED(instance.As(&io)) ||
      FAILED(text.Set(xml.c_str(), static_cast<UINT32>(xml.size()))) ||
      FAILED(io->LoadXml(text.Get())) || FAILED(instance.As(&doc))) {
    return nullptr;
  }
  return doc;
}

}  // namespace

std::wstring Xml(const std::wstring& title, const std::wstring& body) {
  return L"<toast><visual><binding template=\"ToastGeneric\"><text>" + Escape(title) +
         L"</text><text>" + Escape(body) + L"</text></binding></visual></toast>";
}

bool Show(const std::wstring& title, const std::wstring& body,
          std::function<void()> on_click) {
  ComPtr<IToastNotificationManagerStatics> manager;
  if (FAILED(RoGetActivationFactory(
          HStringReference(RuntimeClass_Windows_UI_Notifications_ToastNotificationManager).Get(),
          IID_PPV_ARGS(&manager)))) {
    return false;
  }
  ComPtr<IToastNotifier> notifier;
  NotificationSetting setting;
  // 0 is "enabled"; anything else means Windows won't show it.
  if (FAILED(manager->CreateToastNotifierWithId(HStringReference(kAppId).Get(), &notifier)) ||
      FAILED(notifier->get_Setting(&setting)) || static_cast<int>(setting) != 0) {
    return false;
  }
  const ComPtr<IXmlDocument> doc = Document(Xml(title, body));
  ComPtr<IToastNotificationFactory> factory;
  ComPtr<IToastNotification> note;
  if (!doc ||
      FAILED(RoGetActivationFactory(
          HStringReference(RuntimeClass_Windows_UI_Notifications_ToastNotification).Get(),
          IID_PPV_ARGS(&factory))) ||
      FAILED(factory->CreateToastNotification(doc.Get(), &note))) {
    return false;
  }
  auto handler = Microsoft::WRL::Callback<ActivatedHandler>(
      [on_click](IToastNotification*, IInspectable*) -> HRESULT {
        if (on_click) on_click();
        return S_OK;
      });
  EventRegistrationToken token{};
  if (!handler || FAILED(note->add_Activated(handler.Get(), &token)) ||
      FAILED(notifier->Show(note.Get()))) {
    return false;
  }
  auto& recent = Recent();
  recent.push_back(note);
  while (recent.size() > 8) recent.pop_front();
  return true;
}

}  // namespace toast
