/* WKDBrowserWindowController.m
 *
 * Copyright (C) 2026 Free Software Foundation, Inc.
 */

#import "WKDBrowserWindowController.h"
#include <dispatch/dispatch.h>
#include <string.h>

@implementation _WKDAppSchemeHandler
- (void)webView:(WKWebView *)webView startURLSchemeTask:(id <WKURLSchemeTask>)task
{
  NSString *uri = [[[task request] URL] absoluteString];
  NSString *body = [NSString stringWithFormat:
      @"<!doctype html><html><body style='font-family:sans-serif'>"
      @"<p hidden id=view>%d %@</p>"
      @"<h1>Custom scheme handler</h1>"
      @"<p>WebKit asked the host for this URL:</p>"
      @"<pre style='background:#eef;padding:8px'>%@</pre>"
      @"<p>The framework's <code>WKURLSchemeHandler</code> implementation "
      @"is what produced this page.</p>"
      @"</body></html>",
      viewNumber, [webView isKindOfClass:[WKWebView class]] ? @"view" : @"none", uri];
  NSData *data = [body dataUsingEncoding:NSUTF8StringEncoding];
  NSURLResponse *resp = [[[NSURLResponse alloc]
      initWithURL:[[task request] URL]
         MIMEType:@"text/html"
   expectedContentLength:(NSInteger)[data length]
   textEncodingName:@"utf-8"] autorelease];
  [task didReceiveResponse:resp];
  [task didReceiveData:data];
  [task didFinish];
}
- (void)webView:(WKWebView *)webView stopURLSchemeTask:(id <WKURLSchemeTask>)task
{
  (void)webView; (void)task;
}
@end


/* Test mode: the content rule list compiled from WKDEMO_RULES. */
static WKContentRuleList *gTestRules = nil;

@implementation WKDBrowserWindowController

- (instancetype)init
{
  NSRect frame = NSMakeRect(120, 120, 1100, 750);
  NSUInteger style = NSTitledWindowMask
                   | NSClosableWindowMask
                   | NSMiniaturizableWindowMask
                   | NSResizableWindowMask;
  NSWindow *window = [[[NSWindow alloc]
      initWithContentRect:frame
                styleMask:style
                  backing:NSBackingStoreBuffered
                    defer:NO] autorelease];
  [window setTitle:@"GNUstep WebKit Demo"];
  [window setMinSize:NSMakeSize(640, 480)];

  self = [super initWithWindow:window];
  if (self == nil) {
    return nil;
  }

  [self _buildContentInWindow:window];
  [window setDelegate:(id)self];
  [window setReleasedWhenClosed:NO];

  /* Test mode: when WKDEMO_TEST_MODE=1 in the environment, accept a
   * simple line-oriented command protocol on stdin so an external
   * harness can drive the browser deterministically.  Commands:
   *   GOTO <url>
   *   EVAL <javascript-expr>     -> "WKDEMO_EVAL_RESULT: <repr>" on stderr
   *   STATE                      -> "WKDEMO_STATE: ..." on stderr (size,
   *                                 frame size, URL, title, loading flag,
   *                                 selection length)
   *   RESIZE <width> <height>    -> resize the window
   *   FIND <flags> <text>        -> "WKDEMO_FIND_RESULT: found=0|1"
   *                                 (flags: - or b/c/n)
   *   SNAPSHOT [x y w h [width]]  -> "WKDEMO_SNAPSHOT_RESULT: image:WxH tl= c= br="
   *   IME_MARK <cursor> <text>, IME_COMMIT <text>, IME_UNMARK
   *                              -> NSTextInputClient on the web view
   *   KEYCHARS <text>            -> one key event with several characters
   *   DOWNLOAD_PROGRESS, DOWNLOAD_CANCEL
   *                              -> the latest download (WKDEMO_DOWNLOAD_*)
   *   PANEL                      -> "WKDEMO_PANEL: <name> ok=<OK enabled>",
   *                                 or "none" with no save panel up
   *   PANEL_OK <directory>, PANEL_CANCEL
   *   PROMPT                     -> "WKDEMO_PROMPT: <message>|<field text>",
   *                                 or "none" with no prompt() panel up
   *   PROMPT_OK <text>, PROMPT_CANCEL
   *                              -> set <text> and click OK, or click Cancel
   *   PROMPT_EDIT                -> start editing the field, text selected
   *   PROMPT_KEY RETURN|ESCAPE|BACKSPACE|<text>
   *                              -> a key press, posted to the panel
   *   PROMPT_LAYOUT              -> "WKDEMO_PROMPT_LAYOUT: text=<h> shown=<h>
   *                                 scroller=0|1 panel=<h>"
   *   PROMPT_FOCUS               -> "WKDEMO_PROMPT_FOCUS: key=0|1 editing=0|1":
   *                                 the panel is the key window; the field
   *                                 is being edited
   *   KEY_WINDOW                 -> "WKDEMO_KEY_WINDOW: browser|none|other"
   *   PROMPT_MARK <text>, PROMPT_UNMARK
   *                              -> an input method's marked text in the
   *                                 field, in place of its selection; its end
   *   HTML <html>                -> loadHTMLString: at about:blank
   *   RULES_CLEAR                -> remove WKDEMO_RULES' content rule list
   *   NEW_VIEW                   -> replace the web view, as Mail does for each
   *                                 message, with the same rule list and a
   *                                 myapp: handler of its own, numbered
   *   FOCUS_PAGE                 -> make the web view first responder
   *   RESPONDER                  -> "WKDEMO_RESPONDER: page|before|after|other"
   *                                 (its neighbours in the key view loop)
   *   CLOSE                      -> close the window (the last one quits)
   *   QUIT
   */
  if (getenv("WKDEMO_TEST_MODE") != NULL) {
    _testMode = YES;
    _stdinHandle = [[NSFileHandle fileHandleWithStandardInput] retain];
    [[NSNotificationCenter defaultCenter]
        addObserver:self
           selector:@selector(_stdinDataAvailable:)
               name:NSFileHandleReadCompletionNotification
             object:_stdinHandle];
    [self _readStdin];
    fprintf(stderr, "WKDEMO_READY\n");
    fflush(stderr);
  }

  return self;
}

- (void)_stdinDataAvailable:(NSNotification *)note
{
  NSData *data = [[note userInfo] objectForKey:NSFileHandleNotificationDataItem];
  if ([data length] == 0) {
    /* EOF on stdin → terminate. */
    [NSApp terminate:nil];
    return;
  }
  NSString *blob = [[[NSString alloc] initWithData:data
                                          encoding:NSUTF8StringEncoding]
                       autorelease];
  NSArray *lines = [blob componentsSeparatedByString:@"\n"];
  NSEnumerator *e = [lines objectEnumerator];
  NSString *line;
  while ((line = [e nextObject]) != nil) {
    NSString *cmd = [line stringByTrimmingCharactersInSet:
                         [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([cmd length] == 0) continue;
    [self _handleTestCommand:cmd];
  }
  [self _readStdin];
}

/* Commands are read while a panel is up, too. */
- (void)_readStdin
{
  [_stdinHandle readInBackgroundAndNotifyForModes:
      [NSArray arrayWithObjects:NSDefaultRunLoopMode, NSModalPanelRunLoopMode, nil]];
}

- (void)_handleTestCommand:(NSString *)cmd
{
  if ([cmd hasPrefix:@"GOTO "]) {
    NSString *url = [cmd substringFromIndex:5];
    [_addressField setStringValue:url];
    [self goToAddress:nil];
    fprintf(stderr, "WKDEMO_ACK: GOTO\n");
    fflush(stderr);
  } else if ([cmd hasPrefix:@"EVAL "]) {
    NSString *js = [cmd substringFromIndex:5];
    [_webView evaluateJavaScript:js
               completionHandler:^(id r, NSError *err) {
      NSString *out;
      if (err != nil) {
        out = [NSString stringWithFormat:@"ERROR %@", [err localizedDescription]];
      } else if (r == nil) {
        out = @"undefined";
      } else if ([r isKindOfClass:[NSString class]]) {
        out = [NSString stringWithFormat:@"string %@", r];
      } else if ([r isKindOfClass:[NSNumber class]]) {
        out = [NSString stringWithFormat:@"number %@", r];
      } else {
        out = [NSString stringWithFormat:@"object %@", r];
      }
      fprintf(stderr, "WKDEMO_EVAL_RESULT: %s\n", [out UTF8String]);
      fflush(stderr);
    }];
  } else if ([cmd isEqualToString:@"STATE"]) {
    NSRect vf = [_webView frame];
    NSURL *u  = [_webView URL];
    NSString *t = [_webView title] ?: @"";
    fprintf(stderr, "WKDEMO_STATE: view=%.0fx%.0f url=%s title=%s loading=%d\n",
            vf.size.width, vf.size.height,
            [[u absoluteString] UTF8String] ?: "",
            [t UTF8String],
            (int)[_webView isLoading]);
    fflush(stderr);
  } else if ([cmd isEqualToString:@"STOP"]) {
    [_webView stopLoading];
    fprintf(stderr, "WKDEMO_ACK: STOP\n");
    fflush(stderr);
  } else if ([cmd hasPrefix:@"BACKGROUND "]) {
    BOOL on = ![[cmd substringFromIndex:11] isEqualToString:@"off"];
    [_webView setValue:[NSNumber numberWithBool:on] forKey:@"drawsBackground"];
    fprintf(stderr, "WKDEMO_ACK: BACKGROUND %s\n", on ? "on" : "off");
  } else if ([cmd hasPrefix:@"RESIZE "]) {
    int w = 0, h = 0;
    sscanf([[cmd substringFromIndex:7] UTF8String], "%d %d", &w, &h);
    if (w > 0 && h > 0) {
      NSWindow *win = [self window];
      NSRect f = [win frame];
      f.size.width  = w;
      f.size.height = h;
      [win setFrame:f display:YES animate:NO];
      NSRect winFrame = [win frame];
      NSRect viewFrame = [_webView frame];
      fprintf(stderr, "WKDEMO_ACK: RESIZE want=%dx%d got_win=%.0fx%.0f web=%.0fx%.0f\n",
              w, h,
              winFrame.size.width, winFrame.size.height,
              viewFrame.size.width, viewFrame.size.height);
      fflush(stderr);
    }
  } else if ([cmd hasPrefix:@"WEBVIEW_RESIZE "]) {
    int w = 0, h = 0;
    sscanf([[cmd substringFromIndex:15] UTF8String], "%d %d", &w, &h);
    if (w > 0 && h > 0) {
      [_webView setFrameSize:NSMakeSize(w, h)];
      fprintf(stderr, "WKDEMO_ACK: WEBVIEW_RESIZE %d %d\n", w, h);
      fflush(stderr);
    }
  } else if ([cmd hasPrefix:@"COOKIE_SET "]) {
    /* Format: COOKIE_SET name=value;domain=host */
    NSString *body = [cmd substringFromIndex:11];
    NSArray *parts = [body componentsSeparatedByString:@";"];
    NSString *kv = [parts count] > 0 ? [parts objectAtIndex:0] : @"";
    NSString *dom = [parts count] > 1 ? [parts objectAtIndex:1] : @".test";
    NSArray *kvParts = [kv componentsSeparatedByString:@"="];
    if ([kvParts count] >= 2) {
      [self _testCookieRoundTripTo:[kvParts objectAtIndex:0]
                              value:[kvParts objectAtIndex:1]
                             domain:dom];
    }
    fprintf(stderr, "WKDEMO_ACK: COOKIE_SET\n");
    fflush(stderr);
  } else if ([cmd isEqualToString:@"COOKIE_LIST"]) {
    [self _testReadCookies:^(NSString *out) {
      fprintf(stderr, "WKDEMO_COOKIE_RESULT: %s\n", [out UTF8String]);
      fflush(stderr);
    }];
  } else if ([cmd isEqualToString:@"SNAPSHOT"] || [cmd hasPrefix:@"SNAPSHOT "]) {
    /* SNAPSHOT [x y w h [width]] */
    WKSnapshotConfiguration *sc = nil;
    NSArray *a = [cmd componentsSeparatedByString:@" "];
    if ([a count] >= 5) {
      sc = [[[WKSnapshotConfiguration alloc] init] autorelease];
      [sc setRect:NSMakeRect([[a objectAtIndex:1] doubleValue], [[a objectAtIndex:2] doubleValue],
                             [[a objectAtIndex:3] doubleValue], [[a objectAtIndex:4] doubleValue])];
      if ([a count] >= 6) [sc setSnapshotWidth:[[a objectAtIndex:5] doubleValue]];
    }
    [self _testSnapshot:sc into:^(NSString *out) {
      fprintf(stderr, "WKDEMO_SNAPSHOT_RESULT: %s\n", [out UTF8String]);
      fflush(stderr);
    }];
  } else if ([cmd hasPrefix:@"VISIBILITY "]) {
    /* VISIBILITY hide|unhide (a view above the web view) |
     * orderout|orderin (the window). */
    NSString *what = [cmd substringFromIndex:11];
    NSView *above = [_webView superview];
    if ([what isEqualToString:@"hide"]) [above setHidden:YES];
    else if ([what isEqualToString:@"unhide"]) [above setHidden:NO];
    else if ([what isEqualToString:@"orderout"]) [[self window] orderOut:nil];
    else if ([what isEqualToString:@"orderin"]) [[self window] orderFront:nil];
    fprintf(stderr, "WKDEMO_ACK: VISIBILITY %s\n", [what UTF8String]);
    fflush(stderr);
  } else if ([cmd hasPrefix:@"FIND "]) {
    /* FIND <flags> <text>: flags is "-" or any of b (backwards),
     * c (case-sensitive), n (no wrap).  Logs whether it matched. */
    NSString *rest = [cmd substringFromIndex:5];
    NSRange sp = [rest rangeOfString:@" "];
    NSString *flags = (sp.location == NSNotFound) ? @"-" : [rest substringToIndex:sp.location];
    NSString *text = (sp.location == NSNotFound) ? rest : [rest substringFromIndex:sp.location + 1];
    WKFindConfiguration *cfg = [[[WKFindConfiguration alloc] init] autorelease];
    [cfg setBackwards:[flags rangeOfString:@"b"].location != NSNotFound];
    [cfg setCaseSensitive:[flags rangeOfString:@"c"].location != NSNotFound];
    [cfg setWraps:[flags rangeOfString:@"n"].location == NSNotFound];
    [_webView findString:text
       withConfiguration:cfg
       completionHandler:^(WKFindResult *r) {
      fprintf(stderr, "WKDEMO_FIND_RESULT: found=%d\n", [r matchFound] ? 1 : 0);
      fflush(stderr);
    }];
  } else if ([cmd hasPrefix:@"IME_MARK "]) {
    /* IME_MARK <cursor> <text>: what an input method does while
     * composing. */
    NSString *rest = [cmd substringFromIndex:9];
    NSRange sp = [rest rangeOfString:@" "];
    NSUInteger cur = (NSUInteger)[[rest substringToIndex:sp.location] integerValue];
    [_webView setMarkedText:[rest substringFromIndex:sp.location + 1]
              selectedRange:NSMakeRange(cur, 0)
           replacementRange:NSMakeRange(NSNotFound, 0)];
    fprintf(stderr, "WKDEMO_ACK: IME marked=%d\n", [_webView hasMarkedText] ? 1 : 0);
    fflush(stderr);
  } else if ([cmd hasPrefix:@"IME_COMMIT "]) {
    [_webView insertText:[cmd substringFromIndex:11]
        replacementRange:NSMakeRange(NSNotFound, 0)];
    fprintf(stderr, "WKDEMO_ACK: IME marked=%d\n", [_webView hasMarkedText] ? 1 : 0);
    fflush(stderr);
  } else if ([cmd isEqualToString:@"IME_UNMARK"]) {
    [_webView unmarkText];
    fprintf(stderr, "WKDEMO_ACK: IME marked=%d\n", [_webView hasMarkedText] ? 1 : 0);
    fflush(stderr);
  } else if ([cmd hasPrefix:@"KEYCHARS "]) {
    /* A key event carrying several characters, as GNUstep's XIM
     * input server delivers an input method's committed text. */
    NSString *t = [cmd substringFromIndex:9];
    NSEvent *ev = [NSEvent keyEventWithType:NSKeyDown
                                   location:NSZeroPoint
                              modifierFlags:0
                                  timestamp:0
                               windowNumber:[[self window] windowNumber]
                                    context:nil
                                 characters:t
                charactersIgnoringModifiers:t
                                  isARepeat:NO
                                    keyCode:0];
    [_webView keyDown:ev];
    fprintf(stderr, "WKDEMO_ACK: KEYCHARS\n");
    fflush(stderr);
  } else if ([cmd isEqualToString:@"DOWNLOAD_PROGRESS"]) {
    fprintf(stderr, "WKDEMO_DOWNLOAD_PROGRESS: %lld/%lld\n",
            (long long)[[_download progress] completedUnitCount],
            (long long)[[_download progress] totalUnitCount]);
    fflush(stderr);
  } else if ([cmd isEqualToString:@"DOWNLOAD_CANCEL"]) {
    [_download cancel:^(NSData *resumeData) {
      fprintf(stderr, "WKDEMO_DOWNLOAD_CANCELLED\n");
      fflush(stderr);
    }];
  } else if ([cmd hasPrefix:@"PROMPT"]) {
    /* WKWebView's own prompt() panel: the message (a text view in a
     * scroll view), a field and buttons. */
    NSWindow *w = [NSApp modalWindow];
    NSScrollView *scroll = nil;
    NSTextField *field = nil;
    NSButton *ok = nil, *cancel = nil;
    NSEnumerator *e = [[[w contentView] subviews] objectEnumerator];
    id v;
    while ((v = [e nextObject]) != nil) {
      if ([v isKindOfClass:[NSButton class]]) {
        if ([[v title] isEqualToString:@"OK"]) ok = v;
        else if ([[v title] isEqualToString:@"Cancel"]) cancel = v;
      } else if ([v isKindOfClass:[NSScrollView class]]) {
        scroll = v;
      } else if ([v isKindOfClass:[NSTextField class]] && [v isEditable]) {
        field = v;
      }
    }
    NSTextView *message = [[scroll documentView] isKindOfClass:[NSTextView class]]
        ? [scroll documentView] : nil;
    BOOL post = YES;
    if (w == nil || message == nil || field == nil || ok == nil || cancel == nil) {
      fprintf(stderr, "WKDEMO_PROMPT: none\n");
    } else if ([cmd isEqualToString:@"PROMPT_CANCEL"]) {
      [cancel performClick:nil];
    } else if ([cmd hasPrefix:@"PROMPT_OK "]) {
      [field setStringValue:[cmd substringFromIndex:10]];
      [ok performClick:nil];
    } else if ([cmd isEqualToString:@"PROMPT_EDIT"]) {
      /* Start editing the field, its text selected, as a click would. */
      [w makeFirstResponder:field];
      [field selectText:nil];
      fprintf(stderr, "WKDEMO_ACK: PROMPT_EDIT %d\n",
              [[w firstResponder] isKindOfClass:[NSText class]] ? 1 : 0);
    } else if ([cmd hasPrefix:@"PROMPT_KEY "]) {
      /* A key press, through the event queue as a real one arrives. */
      NSString *k = [cmd substringFromIndex:11];
      unichar del = NSDeleteCharacter;
      NSString *chars = [k isEqualToString:@"RETURN"] ? @"\r"
          : [k isEqualToString:@"ESCAPE"] ? @"\033"
          : [k isEqualToString:@"BACKSPACE"] ? [NSString stringWithCharacters:&del length:1]
          : k;
      [NSApp postEvent:[NSEvent keyEventWithType:NSKeyDown
                                        location:NSZeroPoint
                                   modifierFlags:0
                                       timestamp:0
                                    windowNumber:[w windowNumber]
                                         context:nil
                                      characters:chars
                     charactersIgnoringModifiers:chars
                                       isARepeat:NO
                                         keyCode:0]
               atStart:NO];
      post = NO;
    } else if ([cmd isEqualToString:@"PROMPT_FOCUS"]) {
      fprintf(stderr, "WKDEMO_PROMPT_FOCUS: key=%d editing=%d\n", [w isKeyWindow] ? 1 : 0,
              [[w firstResponder] isKindOfClass:[NSText class]] ? 1 : 0);
    } else if ([cmd hasPrefix:@"PROMPT_MARK "] || [cmd isEqualToString:@"PROMPT_UNMARK"]) {
      id editor = [w firstResponder];
      BOOL can = [editor isKindOfClass:[NSTextView class]];
      if (can && [cmd hasPrefix:@"PROMPT_MARK "]) {
        /* GNUstep keeps the range given as the marked one, so put the
         * text in first and mark exactly it. */
        NSString *t = [cmd substringFromIndex:12];
        NSUInteger at = [editor selectedRange].location;
        [editor insertText:t];
        [editor setMarkedText:t selectedRange:NSMakeRange(at, [t length])];
      } else if (can) {
        [editor unmarkText];
      }
      fprintf(stderr, "WKDEMO_ACK: %s %d\n", [[[cmd componentsSeparatedByString:@" "] objectAtIndex:0] UTF8String],
              can && [editor hasMarkedText] ? 1 : 0);
    } else if ([cmd isEqualToString:@"PROMPT_LAYOUT"]) {
      fprintf(stderr, "WKDEMO_PROMPT_LAYOUT: text=%.0f shown=%.0f scroller=%d panel=%.0f\n",
              NSHeight([message frame]), NSHeight([[scroll contentView] bounds]),
              [scroll hasVerticalScroller] ? 1 : 0, NSHeight([w frame]));
    } else {
      NSString *m = [[message string] stringByReplacingOccurrencesOfString:@"\n"
                                                                withString:@"\\n"];
      fprintf(stderr, "WKDEMO_PROMPT: %s|%s\n", [m UTF8String],
              [[field stringValue] UTF8String]);
    }
    /* Wake the modal loop, as for PANEL below. */
    if (post) {
      [NSApp postEvent:[NSEvent otherEventWithType:NSApplicationDefined
                                          location:NSZeroPoint
                                     modifierFlags:0
                                         timestamp:0
                                      windowNumber:[[self window] windowNumber]
                                           context:nil
                                           subtype:0
                                             data1:0
                                             data2:0]
               atStart:NO];
    }
    fflush(stderr);
  } else if ([cmd hasPrefix:@"PANEL"]) {
    NSSavePanel *panel = (NSSavePanel *)[NSApp modalWindow];
    if (![panel isKindOfClass:[NSSavePanel class]]) {
      fprintf(stderr, "WKDEMO_PANEL: none\n");
    } else if ([cmd isEqualToString:@"PANEL_CANCEL"]) {
      [panel cancel:nil];
    } else if ([cmd hasPrefix:@"PANEL_OK "]) {
      [panel setDirectory:[cmd substringFromIndex:9]];
      [[panel defaultButtonCell] performClick:nil];
    } else {
      fprintf(stderr, "WKDEMO_PANEL: %s ok=%d\n", [[panel nameFieldStringValue] UTF8String],
              [[panel defaultButtonCell] isEnabled] ? 1 : 0);
    }
    /* A modal loop notices it has been stopped at its next event, which
     * a click would have been. */
    [NSApp postEvent:[NSEvent otherEventWithType:NSApplicationDefined
                                        location:NSZeroPoint
                                   modifierFlags:0
                                       timestamp:0
                                    windowNumber:[[self window] windowNumber]
                                         context:nil
                                         subtype:0
                                           data1:0
                                           data2:0]
             atStart:NO];
    fflush(stderr);
  } else if ([cmd hasPrefix:@"HTML "]) {
    [_webView loadHTMLString:[cmd substringFromIndex:5]
                     baseURL:[NSURL URLWithString:@"about:blank"]];
  } else if ([cmd isEqualToString:@"RULES_CLEAR"]) {
    [[[_webView configuration] userContentController] removeContentRuleList:gTestRules];
    fprintf(stderr, "WKDEMO_ACK: RULES_CLEAR\n");
    fflush(stderr);
  } else if ([cmd isEqualToString:@"NEW_VIEW"]) {
    WKWebViewConfiguration *c = [[[WKWebViewConfiguration alloc] init] autorelease];
    [c setWebsiteDataStore:[WKWebsiteDataStore nonPersistentDataStore]];
    [[c defaultWebpagePreferences] setAllowsContentJavaScript:NO];
    if (gTestRules != nil) [[c userContentController] addContentRuleList:gTestRules];
    /* A handler of its own, which says which view it serves. */
    static int views;
    _WKDAppSchemeHandler *scheme = [[[_WKDAppSchemeHandler alloc] init] autorelease];
    scheme->viewNumber = ++views;
    [c setURLSchemeHandler:scheme forURLScheme:@"myapp"];
    WKWebView *old = _webView;
    _webView = [[WKWebView alloc] initWithFrame:[old frame] configuration:c];
    [_webView setNavigationDelegate:(id <WKNavigationDelegate>)self];
    [_webView setUIDelegate:(id <WKUIDelegate>)self];
    [_webView setAutoresizingMask:[old autoresizingMask]];
    [[old superview] replaceSubview:old with:_webView];
    [old setNavigationDelegate:nil];
    [old setUIDelegate:nil];
    [old release];
    fprintf(stderr, "WKDEMO_ACK: NEW_VIEW\n");
    fflush(stderr);
  } else if ([cmd isEqualToString:@"FOCUS_PAGE"]) {
    [[self window] makeFirstResponder:_webView];
  } else if ([cmd isEqualToString:@"RESPONDER"]) {
    /* A field being edited has the window's field editor as responder. */
    id r = [[self window] firstResponder];
    if ([r isKindOfClass:[NSText class]] && [r isFieldEditor]) r = [r delegate];
    fprintf(stderr, "WKDEMO_RESPONDER: %s\n",
            r == _webView ? "page" : r == _evalButton ? "before"
            : r == _statusField ? "after" : "other");
    fflush(stderr);
  } else if ([cmd isEqualToString:@"KEY_WINDOW"]) {
    NSWindow *k = [NSApp keyWindow];
    fprintf(stderr, "WKDEMO_KEY_WINDOW: %s\n",
            k == [self window] ? "browser" : k == nil ? "none" : "other");
    fflush(stderr);
  } else if ([cmd isEqualToString:@"CLOSE"]) {
    [[self window] performClose:nil];
  } else if ([cmd isEqualToString:@"QUIT"]) {
    [NSApp terminate:nil];
  } else {
    fprintf(stderr, "WKDEMO_UNKNOWN: %s\n", [cmd UTF8String]);
    fflush(stderr);
  }
}

- (void)dealloc
{
  if (_stdinHandle != nil) {
    [[NSNotificationCenter defaultCenter] removeObserver:self
                                                    name:NSFileHandleReadCompletionNotification
                                                  object:_stdinHandle];
    [_stdinHandle release];
  }
  [_findBar release];
  [_findField release];
  [_findStatus release];
  [_download setDelegate:nil];
  [_download release];
  [_webView release];
  [_addressField release];
  [_jsField release];
  [_backButton release];
  [_forwardButton release];
  [_reloadButton release];
  [_stopButton release];
  [_evalButton release];
  [_progress release];
  [_statusField release];
  [super dealloc];
}

- (void)_buildContentInWindow:(NSWindow *)window
{
  NSView *content = [window contentView];
  NSRect cb = [content bounds];

  /* Toolbar row: back / forward / reload / stop / address. */
  CGFloat tx = 8.0;
  CGFloat ty = cb.size.height - 36.0;

  _backButton = [[self _makeButtonAt:NSMakePoint(tx, ty)
                              width:60
                              title:@"<"
                             action:@selector(goBack:)] retain];
  [content addSubview:_backButton];
  tx += 64;

  _forwardButton = [[self _makeButtonAt:NSMakePoint(tx, ty)
                                 width:60
                                 title:@">"
                                action:@selector(goForward:)] retain];
  [content addSubview:_forwardButton];
  tx += 64;

  _reloadButton = [[self _makeButtonAt:NSMakePoint(tx, ty)
                                width:80
                                title:@"Reload"
                               action:@selector(reload:)] retain];
  [content addSubview:_reloadButton];
  tx += 84;

  _stopButton = [[self _makeButtonAt:NSMakePoint(tx, ty)
                              width:60
                              title:@"Stop"
                             action:@selector(stopLoading:)] retain];
  [content addSubview:_stopButton];
  tx += 64;

  CGFloat goButtonWidth = 50;
  CGFloat addressWidth  = cb.size.width - tx - 8 - goButtonWidth - 4;
  _addressField = [[NSTextField alloc] initWithFrame:
      NSMakeRect(tx, ty, addressWidth, 26)];
  [_addressField setStringValue:@"https://www.gnustep.org/"];
  [_addressField setTarget:self];
  [_addressField setAction:@selector(goToAddress:)];
  [_addressField setAutoresizingMask:NSViewWidthSizable | NSViewMinYMargin];
  [content addSubview:_addressField];
  tx += addressWidth + 4;

  NSButton *goButton = [self _makeButtonAt:NSMakePoint(tx, ty)
                                     width:goButtonWidth
                                     title:@"Go"
                                    action:@selector(goToAddress:)];
  [goButton setAutoresizingMask:NSViewMinXMargin | NSViewMinYMargin];
  [content addSubview:goButton];

  /* JS row. */
  ty -= 32;
  tx  = 8.0;
  _jsField = [[NSTextField alloc] initWithFrame:
      NSMakeRect(tx, ty, cb.size.width - 16 - 88, 24)];
  [_jsField setStringValue:@"document.title"];
  [[_jsField cell] setPlaceholderString:@"JavaScript expression"];
  [_jsField setAutoresizingMask:NSViewWidthSizable | NSViewMinYMargin];
  [content addSubview:_jsField];

  _evalButton = [[self _makeButtonAt:NSMakePoint(cb.size.width - 80 - 8, ty)
                              width:80
                              title:@"Evaluate"
                             action:@selector(evaluateJS:)] retain];
  [_evalButton setAutoresizingMask:NSViewMinXMargin | NSViewMinYMargin];
  [content addSubview:_evalButton];

  /* Progress + status row at bottom. */
  _progress = [[NSProgressIndicator alloc] initWithFrame:
      NSMakeRect(8, 8, 120, 16)];
  [_progress setIndeterminate:NO];
  [_progress setMinValue:0.0];
  [_progress setMaxValue:1.0];
  [_progress setDoubleValue:0.0];
  [_progress setAutoresizingMask:NSViewMaxXMargin | NSViewMaxYMargin];
  [content addSubview:_progress];

  _statusField = [[NSTextField alloc] initWithFrame:
      NSMakeRect(136, 6, cb.size.width - 144, 18)];
  [_statusField setEditable:NO];
  [_statusField setSelectable:YES];
  [_statusField setBezeled:NO];
  [_statusField setDrawsBackground:NO];
  [_statusField setStringValue:@""];
  [_statusField setAutoresizingMask:NSViewWidthSizable | NSViewMaxYMargin];
  [content addSubview:_statusField];

  /* Find bar — built but hidden by default.  Cmd/Ctrl+F shows it. */
  _findBar = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, cb.size.width, 32)];
  [_findBar setAutoresizingMask:NSViewWidthSizable | NSViewMinYMargin];
  [_findBar setHidden:YES];
  {
    NSButton *close = [self _makeButtonAt:NSMakePoint(8, 4)
                                     width:24
                                     title:@"×"
                                    action:@selector(hideFindBar:)];
    [_findBar addSubview:close];
    _findField = [[NSTextField alloc] initWithFrame:NSMakeRect(36, 4, 400, 24)];
    [[_findField cell] setPlaceholderString:@"Find in page (Enter = next, Shift+Enter = previous, Esc = close)"];
    [_findField setTarget:self];
    [_findField setAction:@selector(findNext:)];
    [_findBar addSubview:_findField];
    NSButton *prev = [self _makeButtonAt:NSMakePoint(444, 4)
                                    width:36 title:@"◀"
                                   action:@selector(findPrevious:)];
    [_findBar addSubview:prev];
    NSButton *next = [self _makeButtonAt:NSMakePoint(484, 4)
                                    width:36 title:@"▶"
                                   action:@selector(findNext:)];
    [_findBar addSubview:next];
    _findStatus = [[NSTextField alloc] initWithFrame:NSMakeRect(528, 6, 300, 18)];
    [_findStatus setEditable:NO];
    [_findStatus setBezeled:NO];
    [_findStatus setDrawsBackground:NO];
    [_findStatus setStringValue:@""];
    [_findBar addSubview:_findStatus];
  }
  [content addSubview:_findBar];

  /* Web view fills the rest. */
  NSRect webFrame = NSMakeRect(8, 36, cb.size.width - 16,
                               cb.size.height - 36 - 8 - 32 - 32);
  WKWebViewConfiguration *config = [[[WKWebViewConfiguration alloc] init] autorelease];
  /* Test switches: WKDEMO_CONTENT_JS=0 stops the page's own scripts
   * (defaultWebpagePreferences); WKDEMO_JS=0 turns JavaScript off
   * altogether (WKPreferences). */
  if (getenv("WKDEMO_CONTENT_JS") != NULL && strcmp(getenv("WKDEMO_CONTENT_JS"), "0") == 0) {
    [[config defaultWebpagePreferences] setAllowsContentJavaScript:NO];
  }
  if (getenv("WKDEMO_JS") != NULL && strcmp(getenv("WKDEMO_JS"), "0") == 0) {
    [[config preferences] setJavaScriptEnabled:NO];
  }

  /* WKDEMO_RULES=<json> compiles a content rule list, stored in
   * $WKDEMO_RULES_DIR, and waits for it, so that the view starts with
   * it, as Mail's reader does.  The reader's store is non-persistent
   * too. */
  if (getenv("WKDEMO_RULES") != NULL && getenv("WKDEMO_RULES_DIR") != NULL) {
    __block BOOL done = NO;
    WKUserContentController *rules = [config userContentController];
    NSURL *dir = [NSURL fileURLWithPath:
                     [NSString stringWithUTF8String:getenv("WKDEMO_RULES_DIR")]];
    [config setWebsiteDataStore:[WKWebsiteDataStore nonPersistentDataStore]];
    [[WKContentRuleListStore storeForURL:dir]
        compileContentRuleListForIdentifier:@"demo"
                     encodedContentRuleList:[NSString stringWithUTF8String:getenv("WKDEMO_RULES")]
                          completionHandler:^(WKContentRuleList *list, NSError *error) {
      gTestRules = [list retain];
      if (list != nil) [rules addContentRuleList:list];
      fprintf(stderr, "WKDEMO_RULES: %s\n",
              list != nil ? "ok" : [[error localizedDescription] UTF8String]);
      fflush(stderr);
      done = YES;
    }];
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:5];
    while (!done && [end timeIntervalSinceNow] > 0) {
      [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                               beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    }
  }

  /* Wire a JS->host message bridge for demonstration purposes. */
  WKUserContentController *ucc = [config userContentController];
  [ucc addScriptMessageHandler:(id <WKScriptMessageHandler>)self name:@"demoBridge"];
  WKUserScript *boot = [[[WKUserScript alloc]
      initWithSource:@"window.WebKitDemoSay = function(msg){"
                      "  window.webkit.messageHandlers.demoBridge.postMessage(msg);"
                      "};"
       injectionTime:WKUserScriptInjectionTimeAtDocumentStart
    forMainFrameOnly:YES] autorelease];
  [ucc addUserScript:boot];

  /* Register a custom myapp:// scheme handler so the Demo menu can
   * exercise the WKURLSchemeHandler / WKURLSchemeTask plumbing. */
  _WKDAppSchemeHandler *scheme = [[[_WKDAppSchemeHandler alloc] init] autorelease];
  [config setURLSchemeHandler:scheme forURLScheme:@"myapp"];

  _webView = [[WKWebView alloc] initWithFrame:webFrame configuration:config];
  [_webView setNavigationDelegate:(id <WKNavigationDelegate>)self];
  [_webView setUIDelegate:(id <WKUIDelegate>)self];
  [_webView setAutoresizingMask:NSViewWidthSizable | NSViewHeightSizable];
  [content addSubview:_webView];

  /* In test mode we don't want the initial auto-load racing the
   * harness's GOTO command.  The harness will pick the URL. */
  if (getenv("WKDEMO_TEST_MODE") == NULL) {
    [self goToAddress:nil];
  }
}

- (NSButton *)_makeButtonAt:(NSPoint)origin
                      width:(CGFloat)width
                      title:(NSString *)title
                     action:(SEL)action
{
  NSButton *b = [[NSButton alloc] initWithFrame:NSMakeRect(origin.x, origin.y, width, 26)];
  [b setBezelStyle:NSRoundedBezelStyle];
  [b setTitle:title];
  [b setTarget:self];
  [b setAction:action];
  return [b autorelease];
}


/* ----------------------------------------------------- Actions */

- (void)goToAddress:(id)sender
{
  (void)sender;
  /* Retained: setStringValue: below frees the field's old string. */
  NSString *raw = [[[_addressField stringValue] retain] autorelease];
  if ([raw length] == 0) {
    return;
  }
  /* Treat the input as already having a scheme if NSURL parses one
   * out — covers http://, https://, file://, data:, about:, etc. */
  NSURL *url = [NSURL URLWithString:raw];
  if (url == nil || [url scheme] == nil) {
    NSString *withScheme = [@"https://" stringByAppendingString:raw];
    [_addressField setStringValue:withScheme];
    url = [NSURL URLWithString:withScheme];
  }
  if (url == nil) {
    [_statusField setStringValue:[NSString stringWithFormat:@"Bad URL: %@", raw]];
    return;
  }
  [_webView loadRequest:[NSURLRequest requestWithURL:url]];
}

- (void)goBack:(id)sender
{
  (void)sender;
  [_webView goBack];
}

- (void)goForward:(id)sender
{
  (void)sender;
  [_webView goForward];
}

- (void)reload:(id)sender
{
  (void)sender;
  [_webView reload];
}

- (void)stopLoading:(id)sender
{
  (void)sender;
  [_webView stopLoading];
}

/* Esc in the find field (or anywhere the find bar is the first
 * responder) closes the find bar.  NSTextField forwards Esc as
 * cancelOperation: up the responder chain. */
- (void)cancelOperation:(id)sender
{
  (void)sender;
  if (_findBarVisible) {
    [self hideFindBar:nil];
  }
}

- (void)showFindBar:(id)sender
{
  (void)sender;
  if (_findBarVisible) {
    [[self window] makeFirstResponder:_findField];
    return;
  }
  _findBarVisible = YES;
  NSView *content = [[self window] contentView];
  NSRect cb = [content bounds];
  /* Place the find bar just below the JS row.  Web view shrinks. */
  CGFloat findBarY = cb.size.height - 36 - 32 - 32;
  [_findBar setFrame:NSMakeRect(0, findBarY, cb.size.width, 32)];
  [_findBar setHidden:NO];
  /* Shrink web view by 32px. */
  NSRect wf = [_webView frame];
  wf.size.height -= 32;
  [_webView setFrame:wf];
  [[self window] makeFirstResponder:_findField];
}

- (void)hideFindBar:(id)sender
{
  (void)sender;
  if (!_findBarVisible) return;
  _findBarVisible = NO;
  [_findBar setHidden:YES];
  NSRect wf = [_webView frame];
  wf.size.height += 32;
  [_webView setFrame:wf];
  [_findStatus setStringValue:@""];
}

- (void)findNext:(id)sender
{
  (void)sender;
  NSString *q = [_findField stringValue];
  if ([q length] == 0) return;
  WKFindConfiguration *cfg = [[[WKFindConfiguration alloc] init] autorelease];
  [cfg setBackwards:NO];
  [cfg setWraps:YES];
  [_webView findString:q
     withConfiguration:cfg
     completionHandler:^(WKFindResult *r) {
    [_findStatus setStringValue:[r matchFound] ? @"Found" : @"Not found"];
  }];
}

- (void)findPrevious:(id)sender
{
  (void)sender;
  NSString *q = [_findField stringValue];
  if ([q length] == 0) return;
  WKFindConfiguration *cfg = [[[WKFindConfiguration alloc] init] autorelease];
  [cfg setBackwards:YES];
  [cfg setWraps:YES];
  [_webView findString:q
     withConfiguration:cfg
     completionHandler:^(WKFindResult *r) {
    [_findStatus setStringValue:[r matchFound] ? @"Found" : @"Not found"];
  }];
}

- (void)zoomIn:(id)sender    { (void)sender; [_webView setPageZoom:[_webView pageZoom] * 1.1]; }
- (void)zoomOut:(id)sender   { (void)sender; [_webView setPageZoom:[_webView pageZoom] / 1.1]; }
- (void)zoomReset:(id)sender { (void)sender; [_webView setPageZoom:1.0]; }

- (void)_testCookieRoundTripTo:(NSString *)key
                          value:(NSString *)value
                         domain:(NSString *)domain
{
  WKHTTPCookieStore *cs = [[WKWebsiteDataStore defaultDataStore] httpCookieStore];
  NSHTTPCookie *c = [NSHTTPCookie cookieWithProperties:[NSDictionary
      dictionaryWithObjectsAndKeys:
        key,                 NSHTTPCookieName,
        value,               NSHTTPCookieValue,
        domain,              NSHTTPCookieDomain,
        @"/",                NSHTTPCookiePath,
        nil]];
  [cs setCookie:c completionHandler:NULL];
}

- (void)_testReadCookies:(void (^)(NSString *))block
{
  WKHTTPCookieStore *cs = [[WKWebsiteDataStore defaultDataStore] httpCookieStore];
  [cs getAllCookies:^(NSArray *cookies) {
    NSMutableArray *bits = [NSMutableArray array];
    NSEnumerator *e = [cookies objectEnumerator];
    NSHTTPCookie *c;
    while ((c = [e nextObject]) != nil) {
      [bits addObject:[NSString stringWithFormat:@"%@@%@=%@",
                                                  [c name], [c domain], [c value]]];
    }
    block([bits componentsJoinedByString:@","]);
  }];
}

static NSString *WKDHex(NSBitmapImageRep *rep, NSInteger x, NSInteger y)
{
  if (x < 0) x = 0;
  if (y < 0) y = 0;
  if (x >= [rep pixelsWide]) x = [rep pixelsWide] - 1;
  if (y >= [rep pixelsHigh]) y = [rep pixelsHigh] - 1;
  const unsigned char *p = [rep bitmapData] + y * [rep bytesPerRow] + x * ([rep bitsPerPixel] / 8);
  return [NSString stringWithFormat:@"%02x%02x%02x", p[0], p[1], p[2]];
}

- (void)_testSnapshot:(WKSnapshotConfiguration *)sc into:(void (^)(NSString *))block
{
  [_webView takeSnapshotWithConfiguration:sc
                         completionHandler:^(NSImage *img, NSError *err) {
    if (err != nil) {
      block([NSString stringWithFormat:@"error:%@", [err localizedDescription]]);
      return;
    }
    if (img == nil) {
      block(@"nil");
      return;
    }
    NSSize sz = [img size];
    NSString *px = @"";
    NSImageRep *r0 = [[img representations] count] ? [[img representations] objectAtIndex:0] : nil;
    if ([r0 isKindOfClass:[NSBitmapImageRep class]]) {
      NSBitmapImageRep *b = (NSBitmapImageRep *)r0;
      NSInteger w = [b pixelsWide], h = [b pixelsHigh];
      /* top-left, centre and bottom-right pixels */
      px = [NSString stringWithFormat:@" tl=%@ c=%@ br=%@", WKDHex(b, 0, 0),
            WKDHex(b, w / 2, h / 2), WKDHex(b, w - 1, h - 1)];
    }
    block([NSString stringWithFormat:@"image:%.0fx%.0f%@", sz.width, sz.height, px]);
  }];
}

- (void)demoFileChooser:(id)sender
{
  (void)sender;
  NSString *html = @"<!doctype html><html><body style='font-family:sans-serif'>"
                   @"<h1>File chooser demo</h1>"
                   @"<p>Clicking the button below pops up <code>NSOpenPanel</code> "
                   @"via the framework's <code>run-file-chooser</code> bridge.</p>"
                   @"<input id=f type=file multiple>"
                   @"<pre id=out style='background:#eef;padding:8px'></pre>"
                   @"<script>"
                   @"document.getElementById('f').addEventListener('change',function(e){"
                   @"  var names=[]; for(var i=0;i<this.files.length;i++)names.push(this.files[i].name);"
                   @"  document.getElementById('out').textContent='Selected: '+names.join(', ');"
                   @"});"
                   @"</script></body></html>";
  [_webView loadHTMLString:html baseURL:nil];
}

- (void)demoCustomScheme:(id)sender
{
  (void)sender;
  [_webView loadRequest:[NSURLRequest requestWithURL:
      [NSURL URLWithString:@"myapp://hello/world?from=demo"]]];
}

- (void)demoHistory:(id)sender
{
  (void)sender;
  WKBackForwardList *list = [_webView backForwardList];
  NSMutableString *html = [NSMutableString stringWithString:
      @"<!doctype html><html><body style='font-family:sans-serif'>"
      @"<h1>Back-Forward History</h1>"];
  WKBackForwardListItem *cur = [list currentItem];
  [html appendString:@"<h2>Back</h2><ol reversed>"];
  NSArray *back = [list backList];
  for (WKBackForwardListItem *it in back) {
    [html appendFormat:@"<li><a href='%@'>%@</a></li>",
                        [[it URL] absoluteString],
                        [it title] ?: [[it URL] absoluteString]];
  }
  [html appendString:@"</ol>"];
  if (cur != nil) {
    [html appendFormat:@"<h2>Current</h2><p><a href='%@'>%@</a></p>",
                        [[cur URL] absoluteString],
                        [cur title] ?: [[cur URL] absoluteString]];
  }
  [html appendString:@"<h2>Forward</h2><ol>"];
  for (WKBackForwardListItem *it in [list forwardList]) {
    [html appendFormat:@"<li><a href='%@'>%@</a></li>",
                        [[it URL] absoluteString],
                        [it title] ?: [[it URL] absoluteString]];
  }
  [html appendString:@"</ol></body></html>"];
  [_webView loadHTMLString:html baseURL:nil];
}

- (void)demoCookieInspector:(id)sender
{
  (void)sender;
  WKHTTPCookieStore *cs = [[WKWebsiteDataStore defaultDataStore] httpCookieStore];
  [cs getAllCookies:^(NSArray *cookies) {
    NSMutableString *html = [NSMutableString stringWithString:
        @"<!doctype html><html><body style='font-family:sans-serif'>"
        @"<h1>Cookie inspector</h1>"];
    [html appendFormat:@"<p>%lu cookies via WKHTTPCookieStore:</p>",
                       (unsigned long)[cookies count]];
    [html appendString:@"<table border=1 cellpadding=4 style='border-collapse:collapse'>"
                       @"<tr><th>Domain</th><th>Name</th><th>Path</th><th>Secure</th></tr>"];
    NSEnumerator *e = [cookies objectEnumerator];
    NSHTTPCookie *c;
    while ((c = [e nextObject]) != nil) {
      [html appendFormat:@"<tr><td>%@</td><td>%@</td><td>%@</td><td>%@</td></tr>",
                          [c domain], [c name], [c path],
                          [c isSecure] ? @"yes" : @"no"];
    }
    [html appendString:@"</table></body></html>"];
    [_webView loadHTMLString:html baseURL:nil];
  }];
}

- (void)evaluateJS:(id)sender
{
  (void)sender;
  NSString *expr = [_jsField stringValue];
  if ([expr length] == 0) {
    return;
  }
  [_webView evaluateJavaScript:expr completionHandler:^(id result, NSError *error) {
    if (error != nil) {
      [_statusField setStringValue:
          [NSString stringWithFormat:@"JS error: %@", [error localizedDescription]]];
      return;
    }
    NSString *desc;
    if (result == nil) {
      desc = @"(undefined)";
    } else {
      desc = [NSString stringWithFormat:@"%@", result];
    }
    [_statusField setStringValue:[NSString stringWithFormat:@"JS => %@", desc]];
  }];
}


/* -------------------------------------------- WKNavigationDelegate */

/* Everything is allowed, except in test mode a myapp: URL whose path
 * is /cancel-me, which is cancelled a moment later.  (Matched by scheme
 * and path, not substring: a data: page carrying such a link has
 * "cancel-me" in its own URL.)  That exercises a
 * decision made after the call returns, as a real host (Mail handing a
 * link to the browser) may do.  Test mode logs each request as
 * WKDEMO_POLICY: <WKNavigationType> <url> newwindow=<0|1>. */
- (void)webView:(WKWebView *)webView
    decidePolicyForNavigationAction:(WKNavigationAction *)action
                    decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler
{
  (void)webView;
  NSString *url = [[[action request] URL] absoluteString];
  if (!_testMode) {
    decisionHandler(WKNavigationActionPolicyAllow);
    return;
  }
  fprintf(stderr, "WKDEMO_POLICY: %ld %s newwindow=%d\n",
          (long)[action navigationType], [url UTF8String] ?: "",
          [action targetFrame] == nil ? 1 : 0);
  fflush(stderr);
  NSURL *u = [[action request] URL];
  if ([[u scheme] isEqualToString:@"myapp"]
      && [[u path] isEqualToString:@"/cancel-me"]) {
    void (^handler)(WKNavigationActionPolicy) = [decisionHandler copy];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
      handler(WKNavigationActionPolicyCancel);
      [handler release];
    });
    return;
  }
  decisionHandler(WKNavigationActionPolicyAllow);
}

/* What WebKit can't show is downloaded.  Test mode logs each response
 * as WKDEMO_RESPONSE: main=<0|1> show=<0|1> <url>, cancels a myapp:
 * response whose path is /cancel-response a moment later, and answers
 * Download for a path ending /late.bin only after a second. */
- (void)webView:(WKWebView *)webView
    decidePolicyForNavigationResponse:(WKNavigationResponse *)response
                      decisionHandler:(void (^)(WKNavigationResponsePolicy))decisionHandler
{
  (void)webView;
  WKNavigationResponsePolicy policy = [response canShowMIMEType]
      ? WKNavigationResponsePolicyAllow : WKNavigationResponsePolicyDownload;
  if (!_testMode) {
    decisionHandler(policy);
    return;
  }
  NSURL *u = [[response response] URL];
  if ([[u path] hasSuffix:@"/late.bin"]) {
    void (^late)(WKNavigationResponsePolicy) = [decisionHandler copy];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1000 * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
      fprintf(stderr, "WKDEMO_RESPONSE_LATE: Download\n");
      fflush(stderr);
      late(WKNavigationResponsePolicyDownload);
      [late release];
    });
    return;
  }
  fprintf(stderr, "WKDEMO_RESPONSE: main=%d show=%d %s\n",
          [response isForMainFrame] ? 1 : 0, [response canShowMIMEType] ? 1 : 0,
          [[u absoluteString] UTF8String] ?: "");
  fflush(stderr);
  if ([[u scheme] isEqualToString:@"myapp"]
      && [[u path] isEqualToString:@"/cancel-response"]) {
    void (^handler)(WKNavigationResponsePolicy) = [decisionHandler copy];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
      handler(WKNavigationResponsePolicyCancel);
      [handler release];
    });
    return;
  }
  decisionHandler(policy);
}

/* With no delegate set, a download asks where to save.  Test mode saves
 * in $WKDEMO_DOWNLOAD_DIR instead and logs what happens: a moment later
 * for a name starting "later", and not at all for "refuse".  With
 * WKDEMO_SAVE_PANEL set, it asks like any other. */
- (void)_startedDownload:(WKDownload *)download from:(const char *)source
{
  if (!_testMode || getenv("WKDEMO_SAVE_PANEL") != NULL) return;
  [_download release];
  _download = [download retain];
  [download setDelegate:self];
  fprintf(stderr, "WKDEMO_DOWNLOAD_STARTED: %s %s\n", source,
          [[[[download originalRequest] URL] absoluteString] UTF8String] ?: "");
  fflush(stderr);
}

- (void)webView:(WKWebView *)webView
    navigationAction:(WKNavigationAction *)action
   didBecomeDownload:(WKDownload *)download
{
  (void)webView; (void)action;
  [self _startedDownload:download from:"action"];
}

- (void)webView:(WKWebView *)webView
    navigationResponse:(WKNavigationResponse *)response
     didBecomeDownload:(WKDownload *)download
{
  (void)webView; (void)response;
  [self _startedDownload:download from:"response"];
}

- (void)download:(WKDownload *)download
    decideDestinationUsingResponse:(NSURLResponse *)response
                 suggestedFilename:(NSString *)name
                 completionHandler:(void (^)(NSURL *))completionHandler
{
  (void)download;
  const char *dir = getenv("WKDEMO_DOWNLOAD_DIR");
  NSURL *dest = nil;
  if (dir != NULL && ![name hasPrefix:@"refuse"]) {
    dest = [NSURL fileURLWithPath:
        [[NSString stringWithUTF8String:dir] stringByAppendingPathComponent:name]];
  }
  fprintf(stderr, "WKDEMO_DOWNLOAD_NAME: %s length=%lld\n", [name UTF8String],
          (long long)[response expectedContentLength]);
  fflush(stderr);
  if ([name hasPrefix:@"later"]) {
    void (^handler)(NSURL *) = [completionHandler copy];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
      handler(dest);
      [handler release];
    });
    return;
  }
  completionHandler(dest);
}

- (void)downloadDidFinish:(WKDownload *)download
{
  fprintf(stderr, "WKDEMO_DOWNLOAD_FINISHED: %lld\n",
          (long long)[[download progress] completedUnitCount]);
  fflush(stderr);
}

- (void)download:(WKDownload *)download didFailWithError:(NSError *)error
                                              resumeData:(NSData *)resumeData
{
  (void)download; (void)resumeData;
  fprintf(stderr, "WKDEMO_DOWNLOAD_FAILED: %s\n", [[error localizedDescription] UTF8String]);
  fflush(stderr);
}

- (void)webView:(WKWebView *)webView
    didStartProvisionalNavigation:(WKNavigation *)navigation
{
  (void)webView; (void)navigation;
  [_statusField setStringValue:@"Loading…"];
}

- (void)webView:(WKWebView *)webView
    didCommitNavigation:(WKNavigation *)navigation
{
  (void)webView; (void)navigation;
  NSURL *u = [webView URL];
  if (u != nil) {
    [_addressField setStringValue:[u absoluteString]];
  }
}

- (void)webView:(WKWebView *)webView
    didFinishNavigation:(WKNavigation *)navigation
{
  (void)navigation;
  [_statusField setStringValue:
      [NSString stringWithFormat:@"Loaded: %@",
                                 [webView title] ?: [[webView URL] absoluteString]]];
  [_progress setDoubleValue:1.0];
  if (_testMode) {
    fprintf(stderr, "WKDEMO_LOADED: %s\n",
            [[[webView URL] absoluteString] UTF8String] ?: "");
    fflush(stderr);
  }
}

- (void)webView:(WKWebView *)webView
    didFailNavigation:(WKNavigation *)navigation
            withError:(NSError *)error
{
  (void)webView; (void)navigation;
  [_statusField setStringValue:
      [NSString stringWithFormat:@"Failed: %@", [error localizedDescription]]];
  if (_testMode) {
    NSURL *failing = [[error userInfo] objectForKey:NSURLErrorFailingURLErrorKey];
    fprintf(stderr, "WKDEMO_FAILED: %s\n",
            [[failing absoluteString] UTF8String] ?: "");
    fflush(stderr);
  }
}

- (void)webView:(WKWebView *)webView
    didFailProvisionalNavigation:(WKNavigation *)navigation
                       withError:(NSError *)error
{
  if (_testMode) {
    fprintf(stderr, "WKDEMO_FAIL: provisional %s %ld\n",
            [[error domain] UTF8String] ?: "", (long)[error code]);
    fflush(stderr);
  }
  [self webView:webView didFailNavigation:navigation withError:error];
}


/* ----------------------------------- WKScriptMessageHandler */

- (void)userContentController:(WKUserContentController *)ucc
      didReceiveScriptMessage:(WKScriptMessage *)message
{
  (void)ucc;
  [_statusField setStringValue:
      [NSString stringWithFormat:@"Bridge[%@] => %@",
                                 [message name], [message body]]];
}


/* KVO-based progress tracking */

- (void)windowDidLoad
{
  [_webView addObserver:self
              forKeyPath:@"estimatedProgress"
                 options:NSKeyValueObservingOptionNew
                 context:NULL];
  [_webView addObserver:self
              forKeyPath:@"title"
                 options:NSKeyValueObservingOptionNew
                 context:NULL];
}

- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary *)change
                       context:(void *)context
{
  (void)object; (void)context;
  if ([keyPath isEqualToString:@"estimatedProgress"]) {
    [_progress setDoubleValue:[_webView estimatedProgress]];
  } else if ([keyPath isEqualToString:@"title"]) {
    NSString *t = [_webView title];
    if ([t length] > 0) {
      [[self window] setTitle:[NSString stringWithFormat:@"%@ — GNUstep WebKit Demo", t]];
    }
  }
}

@end
