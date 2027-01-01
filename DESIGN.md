# gnustep-webkit design

This is a short page for anyone changing this library. It doesn't replace the user documentation. That lives in [README.md](README.md), [Documentation/Overview.md](Documentation/Overview.md) and [CONTRIBUTING.md](CONTRIBUTING.md).

## What it is for

Apple's `WKWebView` API, for GNUstep apps, rendered by WPE WebKit. Code written against `<WebKit/WebKit.h>` on macOS should compile and behave the same here. The long-term home is mainline GNUstep.

## Rules it keeps

1. **Apple's API and behaviour.** Public names, signatures, delegate order and error codes follow Apple's WebKit.
   - Where WPE can't match it, the README's Limitations section says so. The code doesn't invent a different API.
   - Extensions are private (`_`-prefixed) and documented as ours.
2. **Two layers.**
   - The `WK*` classes (`Source/WK*.m`) know AppKit and Apple's API. They never call WPE or GLib directly.
   - The engine backend (`GSWebKitWPE.m`, behind `GSWebKitBackend`) is the only code that touches WPE, libwpe and GLib.
   - A second engine would need only a new backend.
3. **No app or theme favoured.**
   - The library names no consumer.
   - Code that adapts to a theme's run-loop integration detects what's present (a class or a capability). It changes no behaviour for apps without that theme.
4. **Delegate callbacks are synchronous and ordered**, as on Apple. Events tied to a GLib signal (navigation start, commit, finish and fail; policy decisions) reach the delegate inside that signal.
   - Delivery is deferred to the run loop only where running app code inside the GLib dispatch is unsafe. Examples are a modal panel during a download, or a process-termination notice.
   - A deferred delivery checks teardown and identity before it runs.
5. **Lifetimes.** The library uses manual retain/release, and an app may release the view from inside any callback.
   - Code that may run app code (a delegate call, a completion handler, a script message) must keep alive everything it uses after that call returns: itself, its backend and any object it handed over.
   - Back-pointers given to the app never retain the view, and read as nil once the view has gone. Where the toolchain supports zeroing weak references (clang `-fobjc-weak` on libobjc2), they are `__weak`. Otherwise the view clears them as it goes.
   - Delegates are never retained. Only in builds with zeroing weak references do they become nil by themselves: elsewhere, apps must clear them before freeing them.
   - `configure` chooses one mode per build, and the library and tests must agree on it.
6. **The sandbox stays on.**
   - WebKit's web process runs in its bubblewrap sandbox.
   - Tests and docs never set `WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS`.
   - Untrusted content (for example mail) is a first-class use. See the README's "Showing untrusted HTML".
7. **Tested in isolation.** Integration tests run through `Tests/run_isolated.sh` (namespaces, a disposable home, a private bus). Unit tests need no engine. Each change adds a test that fails without it.

## What belongs elsewhere

- **The look of controls and pages:** the GNUstep theme, not this library.
- **Web content and rendering bugs:** WPE WebKit upstream. We carry a workaround here only with a test and a note.
- **App policy** (which links to open, what to block): the app's delegates and configuration.
- **Packaging and runtime dependencies:** gnustep-packager and the consumer's installer. `Documentation/BUILD.md` lists what the library needs.

## Changing it

Send each change as a pull request against `main`, with its tests (see [CONTRIBUTING.md](CONTRIBUTING.md)). A change that breaks one of the rules above needs that rule changed first, here.
