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
| Leave the page with Tab | Works: see below | `tab_leaves_page` |
| Screen reader | **Doesn't work**: WebKit describes the page, but GNUstep doesn't put the app on the accessibility bus. See [ScreenReaders.md](ScreenReaders.md). | `accessibility_tree` (the page only) |

## How Tab leaves the page

WPE WebKit doesn't tell the app when Tab runs past the last link. The page gives up its focus, though, so after each Tab `WKWebView` asks it with `document.hasFocus()` for about a third of a second, then moves to the next or previous key view. So this needs `javaScriptEnabled` (not the page's own scripts), and a page that takes longer than that to handle the key keeps the focus; Tab then goes round the page again.

The page now has the keyboard focus only while its view is the first responder, so it gets `blur` and `focus` events when the user moves to another control and back.
