import AppKit
import WebKit

@MainActor
final class FrameWebView: WKWebView {
    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        removeReloadItems(from: menu)
        if menu.items.isEmpty { menu.cancelTrackingWithoutAnimation() }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let menu = super.menu(for: event) else { return nil }
        removeReloadItems(from: menu)
        return menu.items.isEmpty ? nil : menu
    }

    private func removeReloadItems(from menu: NSMenu) {
        for item in menu.items.reversed() {
            if isReload(item) {
                menu.removeItem(item)
            } else if let submenu = item.submenu {
                removeReloadItems(from: submenu)
            }
        }
        if menu.items.allSatisfy(\.isSeparatorItem) { menu.removeAllItems() }
    }

    private func isReload(_ item: NSMenuItem) -> Bool {
        if let identifier = item.identifier?.rawValue,
           identifier == "WKMenuItemIdentifierReload" || identifier == "WKMenuItemIdentifierReloadFromOrigin" {
            return true
        }
        if let action = item.action,
           action == #selector(WKWebView.reload(_:)) || action == #selector(WKWebView.reloadFromOrigin(_:)) {
            return true
        }
        let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return title == "reload" || title == "reload from origin" || title == "重新加载"
    }
}
