# Accessibility of read-only pages (such as mail)

Reviewed 2026-12-07, with page scripts off (`allowsContentJavaScript = NO`).

| Need | State | Automated check |
|---|---|---|
| Scroll with Page Down, Home, End | Works | `keyboard_reading` |
| Move between links with Tab and Shift-Tab | Works (Shift-Tab did nothing before this review) | `keyboard_reading` |
| See which link has the focus | Works: WebKit's focus outline | `keyboard_reading` |
| Follow a link with Return, through the app's policy | Works | `keyboard_reading` |
| Larger text | Page zoom works | `zoom_roundtrip` |
| Find text | Works | `find_in_page` |
| Leave the page with Tab | **Doesn't work**: see below | none yet |
| Screen reader | **Doesn't work**: GNUstep has no AT-SPI bridge, so nothing would read what WKWebView exposes. WebKit has its own AT-SPI tree, to connect once there is one. | none |

## Follow-up: Tab leaves the page

After the last link, Tab goes back to the first one. A keyboard user can't Tab on to the next control in the window. `WKWebView` sends every Tab to the page and never calls `-selectNextKeyView:`.

First find out whether WPE WebKit tells the app when Tab runs past the last link. If it doesn't, `WKWebView` can look at `document.activeElement` after the key: in the probe it became the body at that point.

Done when a new check passes, in a window with a text field either side of the web view in its key-view loop:

- Tab from the last link moves the first responder to the next field.
- Shift-Tab from the first link moves it to the previous field.
- Tab between links still stays in the page.
- A page with no links doesn't trap Tab.
