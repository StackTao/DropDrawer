#pragma once

#include <gio/gio.h>
#include <functional>
#include <memory>
#include <string>

// Drop the returned handle to close the portal session and pending dialog.
class ShortcutPortal;
std::shared_ptr<ShortcutPortal> BindPortalShortcut(
    GDBusConnection* bus, std::string description, std::string trigger,
    std::function<void()> activate,
    std::function<void(const std::string&)> changed);
