# Screen readers and WKWebView

Checked 2026-12-07 with WPE WebKit 2.48.3 and GNUstep GUI 0.32, page scripts off (`allowsContentJavaScript = NO`) and WebKit's sandbox on.

**A screen reader can't read a page yet.** WebKit's half works; GNUstep's doesn't exist.

| Part | State |
|---|---|
| The page (WebKit's web process) | Works. It joins the accessibility (AT-SPI) bus and describes headings with their levels, paragraphs, links with their addresses, image descriptions, lists, quotes and tables. `test_accessibility_tree` checks the main ones. |
| From the page to the app | Missing. WebKit hands the app the page's address on the bus through an ATK socket (`atk_socket_embed`), which does nothing without an ATK bridge in the app. |
| The app and its windows | Missing. GNUstep puts neither on the bus, so the list of apps a screen reader starts from doesn't have this one. |

To finish it, GNUstep GUI needs to put the app, its windows and its views on the AT-SPI bus, and `WKWebView` needs to pass on the page's address as its child. The first part is GNUstep's, and serves every app.

Not tested: a real screen reader (such as Orca), focus and caret announcements, and frames.
