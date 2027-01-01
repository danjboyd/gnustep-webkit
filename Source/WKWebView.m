/* WKWebView.m
 *
 * NSView subclass that hosts a GSWebKitBackend and exposes the
 * Apple-style WKWebView API.
 *
 * Coordinate system: the view is -isFlipped, so NSView local
 * coordinates have origin at the top-left, matching the web engine's
 * own coordinate space.  This avoids per-event flipping.
 *
 * Copyright (C) 2026 Free Software Foundation, Inc.
 *
 * This library is free software; you can redistribute it and/or modify
 * it under the terms of the GNU Lesser General Public License as
 * published by the Free Software Foundation; either version 2 of the
 * License, or (at your option) any later version.
 */

#import <WebKit/WKWebView.h>
#import <WebKit/WKError.h>

#import "GSWebKitBackend.h"
#import "GSWebKitInternal.h"

#include <stdint.h>
#include <stdlib.h>
#include <time.h>

/* X11 keysym values for named keys.  Copied here rather than dragging
 * in <X11/keysymdef.h> as a hard build dependency. */
#define GS_WKKEY_BackSpace 0xff08
#define GS_WKKEY_Tab       0xff09
#define GS_WKKEY_Return    0xff0d
#define GS_WKKEY_Escape    0xff1b
#define GS_WKKEY_Left      0xff51
#define GS_WKKEY_Up        0xff52
#define GS_WKKEY_Right     0xff53
#define GS_WKKEY_Down      0xff54
#define GS_WKKEY_PageUp    0xff55
#define GS_WKKEY_PageDown  0xff56
#define GS_WKKEY_Home      0xff50
#define GS_WKKEY_End       0xff57
#define GS_WKKEY_Insert    0xff63
#define GS_WKKEY_Delete    0xffff
#define GS_WKKEY_F1        0xffbe   /* F2..F12 are F1+n */
#define GS_WKKEY_Shift_L   0xffe1
#define GS_WKKEY_Shift_R   0xffe2
#define GS_WKKEY_Control_L 0xffe3
#define GS_WKKEY_Control_R 0xffe4
#define GS_WKKEY_Alt_L     0xffe9
#define GS_WKKEY_Alt_R     0xffea
#define GS_WKKEY_Meta_L    0xffe7
#define GS_WKKEY_Meta_R    0xffe8

/* WPE modifier bits we want to convey. */
#define GS_WK_MOD_CTRL    (1u << 0)
#define GS_WK_MOD_SHIFT   (1u << 1)
#define GS_WK_MOD_ALT     (1u << 2)
#define GS_WK_MOD_META    (1u << 3)
#define GS_WK_MOD_BUTTON1 (1u << 20)
#define GS_WK_MOD_BUTTON2 (1u << 21)
#define GS_WK_MOD_BUTTON3 (1u << 22)

/* Optional verbose event tracing.  Enabled by WKDEMO_TRACE_EVENTS=1 in
 * the environment.  Cheap when disabled (one branch). */
static int GSWK_TraceEvents(void)
{
  static int v = -1;
  if (v < 0) {
    const char *env = getenv("WKDEMO_TRACE_EVENTS");
    v = (env != NULL && env[0] != '\0' && env[0] != '0') ? 1 : 0;
  }
  return v;
}

#define GSWK_TRACE(fmt, ...) do { \
    if (GSWK_TraceEvents()) { fprintf(stderr, "WKWV " fmt "\n", ##__VA_ARGS__); fflush(stderr); } \
  } while (0)


@interface WKWebView () <GSWebKitBackendHost, NSTextInputClient>
@end

/* Protocols adopted only in the class extension above are not
 * recorded in the runtime with this toolchain (class_copyProtocolList
 * comes back empty), so input servers asking conformsToProtocol:
 * would be told NO.  A category carries the adoption at load time. */
@interface WKWebView (GSTextInputClient) <NSTextInputClient>
@end
@implementation WKWebView (GSTextInputClient)
@end


/* Seconds that setting the system's clock doesn't change.  GNUstep's
 * timers do go by that clock: when it is set back, every NSTimer in the
 * app, the GLib pump's included, stops until it has caught up.  So the
 * pump can't make up for a late -_answerSnapshots. */
static NSTimeInterval
GSWKNow(void)
{
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return t.tv_sec + t.tv_nsec / 1e9;
}

/* A snapshot waiting for the page to paint. */
/* The prompt() panel used when the UI delegate doesn't provide one.
 * Its buttons stop the modal loop with NSAlert's return codes. */
@interface _GSWKPromptPanelTarget : NSObject
- (void)ok:(id)sender;
- (void)cancel:(id)sender;
@end
@implementation _GSWKPromptPanelTarget
- (void)ok:(id)sender
{
  (void)sender;
  [NSApp stopModalWithCode:NSAlertFirstButtonReturn];
}
- (void)cancel:(id)sender
{
  (void)sender;
  [NSApp stopModalWithCode:NSAlertSecondButtonReturn];
}
@end

/* Return, Enter and Escape answer the panel while the field is being
 * edited: the field editor would otherwise take Enter, and GNUstep's
 * button key equivalents don't match it.  Text still being edited is
 * kept: the caller validates the field before reading it.  Text an
 * input method has marked keeps its keys: Return ends the composition,
 * not the panel. */
@interface _GSWKPromptPanel : NSPanel
{
@public
  NSButton *okButton;
  NSButton *cancelButton;
}
@end
@implementation _GSWKPromptPanel
- (BOOL)_composing
{
  id editor = [self firstResponder];
  return [editor respondsToSelector:@selector(hasMarkedText)]
      && [editor hasMarkedText];
}
/* NSApp offers keys here first: the buttons' equivalents (Return,
 * Escape) mustn't take a key that belongs to a composition. */
- (BOOL)performKeyEquivalent:(NSEvent *)event
{
  if ([self _composing]) return NO;
  return [super performKeyEquivalent:event];
}
- (void)sendEvent:(NSEvent *)event
{
  if ([event type] == NSKeyDown
      && ([event modifierFlags] & (NSCommandKeyMask | NSControlKeyMask
                                   | NSAlternateKeyMask)) == 0
      && ![self _composing]) {
    NSString *c = [event charactersIgnoringModifiers];
    if ([c isEqualToString:@"\r"] || [c isEqualToString:@"\003"]) {
      [okButton performClick:self];
      return;
    }
    if ([c isEqualToString:@"\033"]) {
      [cancelButton performClick:self];
      return;
    }
  }
  [super sendEvent:event];
}
@end

/* The tallest the message gets before it scrolls. */
#define GSWK_PROMPT_MESSAGE_MAX 240.0

/* Runs the panel; the field's text on OK, nil on Cancel.  The message
 * wraps, and the panel grows to fit it, up to GSWK_PROMPT_MESSAGE_MAX;
 * a longer one scrolls. */
static NSString *GSWKRunPromptPanel(NSString *message, NSString *defaultText)
{
  const CGFloat width = 360, margin = 16;
  NSSize box = [NSScrollView contentSizeForFrameSize:NSMakeSize(width - 2 * margin, 100)
                               hasHorizontalScroller:NO
                                 hasVerticalScroller:YES
                                          borderType:NSNoBorder];
  NSTextView *text = [[[NSTextView alloc]
      initWithFrame:NSMakeRect(0, 0, box.width, 10)] autorelease];
  [text setEditable:NO];
  [text setSelectable:YES];
  [text setDrawsBackground:NO];
  [text setHorizontallyResizable:NO];
  [text setVerticallyResizable:YES];
  [text setMinSize:NSMakeSize(box.width, 0)];
  [text setMaxSize:NSMakeSize(box.width, 1e7)];
  [[text textContainer] setWidthTracksTextView:YES];
  [text setString:message ?: @""];
  [text sizeToFit];
  NSLayoutManager *lm = [text layoutManager];
  CGFloat needed = NSHeight([lm usedRectForTextContainer:[text textContainer]])
      + 2 * [text textContainerInset].height;
  if (needed < 17) needed = 17;
  BOOL scrolls = needed > GSWK_PROMPT_MESSAGE_MAX;
  CGFloat shown = scrolls ? GSWK_PROMPT_MESSAGE_MAX : needed;
  [text setFrameSize:NSMakeSize(box.width, needed)];

  /* From the bottom: buttons, the field, then the message. */
  CGFloat messageY = 14 + 28 + 16 + 24 + 12;
  _GSWKPromptPanel *panel = [[_GSWKPromptPanel alloc]
      initWithContentRect:NSMakeRect(0, 0, width, messageY + shown + margin)
                styleMask:NSTitledWindowMask
                  backing:NSBackingStoreBuffered
                    defer:YES];
  [panel setReleasedWhenClosed:NO];
  [panel setTitle:@"JavaScript"];
  NSView *content = [panel contentView];

  NSScrollView *scroll = [[[NSScrollView alloc]
      initWithFrame:NSMakeRect(margin, messageY, width - 2 * margin, shown)] autorelease];
  [scroll setBorderType:NSNoBorder];
  [scroll setHasHorizontalScroller:NO];
  [scroll setHasVerticalScroller:scrolls];
  [scroll setDrawsBackground:NO];
  [scroll setDocumentView:text];
  [text scrollRangeToVisible:NSMakeRange(0, 0)];
  [content addSubview:scroll];

  NSTextField *field = [[[NSTextField alloc]
      initWithFrame:NSMakeRect(margin, 58, width - 2 * margin, 24)] autorelease];
  [field setStringValue:defaultText ?: @""];
  [content addSubview:field];

  _GSWKPromptPanelTarget *target = [[_GSWKPromptPanelTarget alloc] init];
  NSButton *cancel = [[[NSButton alloc]
      initWithFrame:NSMakeRect(168, 14, 84, 28)] autorelease];
  [cancel setTitle:@"Cancel"];
  [cancel setKeyEquivalent:@"\033"];
  [cancel setTarget:target];
  [cancel setAction:@selector(cancel:)];
  [content addSubview:cancel];
  NSButton *ok = [[[NSButton alloc]
      initWithFrame:NSMakeRect(260, 14, 84, 28)] autorelease];
  [ok setTitle:@"OK"];
  [ok setKeyEquivalent:@"\r"];
  [ok setTarget:target];
  [ok setAction:@selector(ok:)];
  [content addSubview:ok];
  panel->okButton = ok;
  panel->cancelButton = cancel;

  [panel setInitialFirstResponder:field];
  [panel center];
  /* GNUstep's modal session makes the window key before it orders it
   * front; for this panel the key window stayed the web view's, with or
   * without a window manager, and real key presses never reached the
   * panel.  Put it on screen and make it key first. */
  NSWindow *previousKey = [[NSApp keyWindow] retain];
  [panel makeKeyAndOrderFront:nil];
  NSInteger r = [NSApp runModalForWindow:panel];
  /* Text still in the field editor belongs to the answer. */
  [field validateEditing];
  NSString *answer = (r == NSAlertFirstButtonReturn)
      ? [[[field stringValue] copy] autorelease] : nil;
  [panel orderOut:nil];
  /* With no window manager nothing hands the keyboard back, and GNUstep
   * still names the panel as the key window once it is ordered out. */
  if (previousKey != nil && previousKey != panel && [previousKey isVisible]
      && ([NSApp keyWindow] == panel || [NSApp keyWindow] == nil))
    [previousKey makeKeyWindow];
  [previousKey release];
  [panel release];
  [target release];
  return answer;
}

@interface _GSWKPendingSnapshot : NSObject
{
@public
  WKSnapshotConfiguration *configuration;
  void (^handler)(NSImage *, NSError *);
  NSTimeInterval asked;
  NSTimeInterval firstPaint;   /* since then; 0: none */
  BOOL painted;                /* long enough ago: see -_settleIfPainted */
}
@end
@implementation _GSWKPendingSnapshot
- (void)dealloc
{
  [configuration release];
  [handler release];
  [super dealloc];
}
@end

@interface WKWebView (GSActivity)
- (void)_updateActivity;
- (void)_startSettling;
- (void)_settleIfPainted;
- (void)_scheduleSnapshots;
- (BOOL)_isOnScreen;
@end

/* Every live view, not retained.  Main thread only. */
static NSHashTable *GSWKLiveViews = nil;

void
GSWKUpdateAllViewActivity(void)
{
  if ([GSWKLiveViews count] == 0) return;
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  /* A copy, which retains them. */
  NSEnumerator *e = [[GSWKLiveViews allObjects] objectEnumerator];
  WKWebView *v;
  while ((v = [e nextObject]) != nil) {
    [v _updateActivity];
    [v _settleIfPainted];
  }
  [pool release];
}


@implementation WKWebView
{
  WKWebViewConfiguration   *_configuration;
  GSWebKitBackend          *_backend;
  WKBackForwardList        *_backForwardList;

  /* Delegates: weak, per Apple convention. */
  id <WKNavigationDelegate> _navigationDelegate;
  id <WKUIDelegate>         _UIDelegate;

  /* Mirrored state (so KVO-style getters are cheap). */
  NSURL    *_currentURL;
  NSString *_currentTitle;
  double    _estimatedProgress;
  BOOL      _isLoading;
  NSString *_customUserAgent;
  BOOL      _allowsBackForwardNavigationGestures;

  /* In-flight navigation token; returned from load... and threaded
   * through delegate callbacks. */
  WKNavigation *_currentNavigation;
  /* Responses answered Download whose downloads haven't started, oldest
   * first.  Each is used once, by the first download of its URL; the
   * rest are dropped when a new navigation starts or loading stops.
   * By URL because WPE 2.48 gives nothing better: the download carries
   * a new WebKitURIRequest and no ID.  See README, Limitations. */
  NSMutableArray *_downloadResponses;
  BOOL _tabBackwards;    /* -_leavePageIfTabbedOut: */
  int _tabChecks;
  NSUInteger _tabOperation;   /* which Tab; a late answer about an earlier one is ignored */
  uint64_t      _navigationCounter;

  /* Bitmask of buttons currently held.  WPE expects these bits ORed
   * into the modifiers field on every pointer event (motion or button)
   * so the engine can distinguish a hover from a drag. */
  uint32_t      _pressedButtons;

  /* Mouse-moved tracking.  Without this AppKit does not call
   * -mouseMoved: at all, so :hover / onmouseover / mouseenter
   * JS handlers in the engine never fire.  GNUstep only implements
   * the legacy -addTrackingRect:owner:userData:assumeInside: API
   * (NSTrackingArea is declared in headers but isn't wired into
   * NSView), so we use that. */
  NSTrackingRectTag _trackingTag;
  BOOL              _hasTrackingTag;

  /* Cursor the engine has asked us to display.  Updated when WebKit's
   * mouse-target-changed signal fires; consulted from -cursorUpdate:
   * and applied directly when the mouse moves so the visible cursor
   * matches what's hovered. */
  NSCursor *_engineCursor;

  /* Latest hit-test info from the engine.  Used by the context menu
   * to vary items (Copy Link / Open Image / etc.). */
  NSDictionary *_mouseTargetInfo;

  /* NO: the engine paints no background and the view is not opaque
   * (KVC drawsBackground, as on macOS). */
  BOOL _drawsBackground;

  /* What the page was last told: see -_updateActivity. */
  BOOL _isFocused;       /* first responder */
  BOOL _activityKnown;
  BOOL _toldVisible, _toldInWindow, _toldFocused;

  /* The page has just become visible, and its last frame may be from
   * before: see -_settleIfPainted. */
  BOOL _isSettling;
  NSTimeInterval _settleStart;
  NSTimeInterval _firstPaint, _lastPaint;   /* since then; 0: none */
  NSMutableArray *_pendingSnapshots;        /* _GSWKPendingSnapshot, waiting for that */

  /* Without a background, frames are blended through this off-screen
   * window, kept while the frame size stays the same: GNUstep's
   * -drawInRect:...hints: would make a new window for every frame. */
  NSCachedImageRep *_blendCache;
  NSInteger _blendGState;
  /* The context that defined _blendGState: the cache window's.  The
   * gstate is undefined through it, whatever context is current (none,
   * in -dealloc).  GNUstep's backends keep gstates per context class,
   * so it can be drawn from in any context of that class: the view's
   * window has its own context of the same class. */
  NSGraphicsContext *_blendContext;
}

@synthesize configuration         = _configuration;
@synthesize navigationDelegate    = _navigationDelegate;
@synthesize UIDelegate            = _UIDelegate;
@synthesize backForwardList       = _backForwardList;
@synthesize URL                   = _currentURL;
@synthesize title                 = _currentTitle;
@synthesize estimatedProgress     = _estimatedProgress;
@synthesize loading               = _isLoading;
@synthesize customUserAgent       = _customUserAgent;
@synthesize allowsBackForwardNavigationGestures = _allowsBackForwardNavigationGestures;


/* -------------------------------------------------------------- Init */

- (instancetype)initWithFrame:(NSRect)frame
                configuration:(WKWebViewConfiguration *)configuration
{
  self = [super initWithFrame:frame];
  if (self == nil) {
    return nil;
  }
  if (configuration != nil) {
    _configuration = [configuration copy];
  } else {
    _configuration = [[WKWebViewConfiguration alloc] init];
  }

  _backForwardList = [[WKBackForwardList alloc] init];

  _backend = [[GSWebKitBackend backendWithConfiguration:_configuration] retain];
  if (_backend == nil) {
    NSLog(@"WKWebView: no web engine backend available");
    [self release];
    return nil;
  }
  [_backend setHost:self];
  [_backend setSize:frame.size scale:1.0];
  _drawsBackground = YES;

  [self _wireScriptMessageHandlersFromController:[_configuration userContentController]];
  /* Rule lists added or removed later reach the engine too. */
  [[_configuration userContentController] _addWebView:self];

  if (GSWKLiveViews == nil) {
    GSWKLiveViews = [[NSHashTable hashTableWithOptions:
        NSPointerFunctionsOpaqueMemory | NSPointerFunctionsOpaquePersonality] retain];
  }
  [GSWKLiveViews addObject:self];
  [self _updateActivity];

  return self;
}

- (instancetype)initWithFrame:(NSRect)frame
{
  return [self initWithFrame:frame
              configuration:[[[WKWebViewConfiguration alloc] init] autorelease]];
}

- (instancetype)initWithCoder:(NSCoder *)coder
{
  /* No nib serialisation support in v1; behave as default. */
  return [self initWithFrame:NSMakeRect(0, 0, 800, 600)];
}

- (void)dealloc
{
  [GSWKLiveViews removeObject:self];
  [NSObject cancelPreviousPerformRequestsWithTarget:self];
  [[_configuration userContentController] _removeWebView:self];
  if (_backend != nil) {
    [_backend setHost:nil];
    [_backend shutdown];
  }
  [self _dropBlendCache];
  [_backend release];
  [_configuration release];
  [_backForwardList release];
  [_currentURL release];
  [_currentTitle release];
  [_customUserAgent release];
  [_currentNavigation release];
  [_downloadResponses release];
  if (_hasTrackingTag) {
    [self removeTrackingRect:_trackingTag];
    _hasTrackingTag = NO;
  }
  [_engineCursor release];
  [_mouseTargetInfo release];
  [_pendingSnapshots release];
  [super dealloc];
}


- (void)_wireScriptMessageHandlersFromController:(WKUserContentController *)ucc
{
  if (ucc == nil) return;
  NSEnumerator *e = [[ucc _handlers] objectEnumerator];
  _GSWKScriptHandlerRegistration *reg;
  while ((reg = [e nextObject]) != nil) {
    if ([reg->_name length] > 0) {
      [_backend registerScriptMessageHandlerName:reg->_name];
    }
  }

  NSEnumerator *se = [[ucc userScripts] objectEnumerator];
  WKUserScript *s;
  while ((s = [se nextObject]) != nil) {
    [_backend addUserScript:[s source]
              injectionTime:(NSInteger)[s injectionTime]
           forMainFrameOnly:[s isForMainFrameOnly]];
  }
}


/* ----------------------------------------------------------- NSView */

- (BOOL)isFlipped
{
  return YES;
}

- (BOOL)isOpaque
{
  return _drawsBackground;
}

- (BOOL)drawsBackground
{
  return _drawsBackground;
}

- (void)setDrawsBackground:(BOOL)drawsBackground
{
  if (_drawsBackground == drawsBackground) return;
  _drawsBackground = drawsBackground;
  [_backend setDrawsBackground:drawsBackground];
  if (drawsBackground) [self _dropBlendCache];
  [self setNeedsDisplay:YES];
}

- (void)_userContentRuleListsDidChange:(WKUserContentController *)controller
{
  [_backend setContentRuleLists:[controller _ruleLists]];
}

- (BOOL)acceptsFirstResponder
{
  return YES;
}

/* The page has the keyboard focus while the view is first responder. */
- (BOOL)becomeFirstResponder
{
  _isFocused = YES;
  [self _updateActivity];
  return YES;
}

- (BOOL)resignFirstResponder
{
  [self _forgetTab];
  _isFocused = NO;
  [self _updateActivity];
  return YES;
}

/* Tells the page what has changed about its view.  It is visible when
 * it is in a window that is on screen (not ordered out or miniaturized)
 * and neither it nor a view above it is hidden: otherwise WebKit stops
 * painting and animating it, and document.hidden is true.  The focus
 * has no say in that. */
- (BOOL)_isOnScreen
{
  return [[self window] isVisible] && ![self isHiddenOrHasHiddenAncestor];
}

- (void)_updateActivity
{
  if (_backend == nil) return;
  BOOL inWindow = ([self window] != nil);
  BOOL visible = [self _isOnScreen];
  /* A page that isn't on screen paints only while it counts as visible. */
  if ([_pendingSnapshots count] > 0) visible = inWindow = YES;
  if (visible && !(_activityKnown && _toldVisible)) [self _startSettling];
  if (_activityKnown && visible == _toldVisible && inWindow == _toldInWindow
      && _isFocused == _toldFocused) {
    return;
  }
  _activityKnown = YES;
  _toldVisible = visible;
  _toldInWindow = inWindow;
  _toldFocused = _isFocused;
  GSWK_TRACE("activity visible=%d inWindow=%d focused=%d", visible, inWindow, _isFocused);
  [_backend setVisible:visible inWindow:inWindow focused:_isFocused];
}


- (void)setFrameSize:(NSSize)newSize
{
  [super setFrameSize:newSize];
  GSWK_TRACE("setFrameSize %.0fx%.0f", newSize.width, newSize.height);
  [_backend setSize:newSize scale:1.0];
  [self _updateTrackingArea];
}

- (void)_updateTrackingArea
{
  if (_hasTrackingTag) {
    [self removeTrackingRect:_trackingTag];
    _hasTrackingTag = NO;
  }
  if ([self window] == nil) {
    return;
  }
  _trackingTag = [self addTrackingRect:[self bounds]
                                 owner:self
                              userData:NULL
                          assumeInside:NO];
  _hasTrackingTag = YES;
}

- (void)viewDidMoveToWindow
{
  [super viewDidMoveToWindow];
  /* A window being deallocated doesn't have its first responder resign. */
  if ([[self window] firstResponder] != self) _isFocused = NO;
  [self _updateTrackingArea];
  /* AppKit only delivers -mouseMoved: when the window is opted in.
   * Without this, the tracking rect still gives us mouseEntered:
   * and mouseExited:, but motion events in between are dropped and
   * the engine never sees :hover / onmouseover / pointermove with
   * no buttons. */
  [[self window] setAcceptsMouseMovedEvents:YES];
}

- (void)mouseEntered:(NSEvent *)event
{
  /* Treat enter as a position update so the engine can fire
   * mouseenter/mouseover for whatever element is under the cursor. */
  [self mouseMoved:event];
}

- (void)mouseExited:(NSEvent *)event
{
  /* Send one final motion event far off-view so :hover / mouseleave
   * clear on the engine side.  WPE has no dedicated "exited" event,
   * but a motion event with out-of-bounds coordinates does the trick. */
  uint32_t m = [self _modifiersForEvent:event];
  uint32_t t = GSWK_TimestampFromEvent(event);
  [_backend dispatchPointerMoveAt:NSMakePoint(-1, -1)
                        modifiers:m
                        timestamp:t];
}

- (void)setFrame:(NSRect)frameRect
{
  [super setFrame:frameRect];
  GSWK_TRACE("setFrame %.0fx%.0f", frameRect.size.width, frameRect.size.height);
  [_backend setSize:frameRect.size scale:1.0];
}

- (void)resizeWithOldSuperviewSize:(NSSize)oldSize
{
  [super resizeWithOldSuperviewSize:oldSize];
  NSSize cur = [self frame].size;
  GSWK_TRACE("resizeWithOldSuperviewSize old=%.0fx%.0f new=%.0fx%.0f",
             oldSize.width, oldSize.height, cur.width, cur.height);
  [_backend setSize:cur scale:1.0];
}

- (void)drawRect:(NSRect)dirtyRect
{
  (void)dirtyRect;
  NSRect bounds = [self bounds];
  NSBitmapImageRep *rep = [_backend takeCurrentFrame];

  if (rep == nil) {
    if (_drawsBackground) {
      [[NSColor whiteColor] set];
      NSRectFill(bounds);
    }
    return;
  }

  /* Draw the bitmap at its NATIVE pixel size, anchored at the
   * top-left (we are -isFlipped).  Do not let drawInRect: scale us:
   * during a live resize, the engine has not yet produced a frame at
   * the new size, and stretching the previous frame produces the
   * distortion the user noticed.  Anything outside the bitmap (i.e.
   * while the view is growing faster than the engine can repaint) is
   * filled white so the gap is invisible. */
  NSSize bs = NSMakeSize((CGFloat)[rep pixelsWide], (CGFloat)[rep pixelsHigh]);
  if (_drawsBackground
      && (bs.width  < bounds.size.width  - 0.5 ||
          bs.height < bounds.size.height - 0.5)) {
    [[NSColor whiteColor] set];
    NSRectFill(bounds);
  }
  NSRect dst = NSMakeRect(0.0, 0.0, bs.width, bs.height);
  if (_drawsBackground) {
    /* An opaque frame is simply copied in.  -draw puts the bitmap
     * straight into the view's context; -drawInRect:...hints: would
     * scale it through a temporary off-screen window on GNUstep, a new
     * X window and several round trips per frame.  -draw ignores our
     * flip, so flip the CTM ourselves: the bitmap's top row goes at
     * y = 0. */
    NSGraphicsContext *ctx = [NSGraphicsContext currentContext];
    [ctx saveGraphicsState];
    NSAffineTransform *flip = [NSAffineTransform transform];
    [flip translateXBy:0.0 yBy:bs.height];
    [flip scaleXBy:1.0 yBy:-1.0];
    [flip concat];
    [rep draw];
    [ctx restoreGraphicsState];
    return;
  }
  /* Without a background the frame has transparent pixels: blend them
   * over what the superview drew instead of copying them in.  -draw
   * can't (it always copies), so copy the frame into a kept off-screen
   * window and blend from there. */
  NSGraphicsContext *ctx = [NSGraphicsContext currentContext];
  if (_blendCache != nil
      && (!NSEqualSizes([_blendCache size], bs)
          || [ctx class] != [_blendContext class])) {
    [self _dropBlendCache];
  }
  if (_blendCache == nil && [ctx supportsDrawGState]) {
    NSCachedImageRep *cache =
        [[NSCachedImageRep alloc] initWithSize:bs
                                         depth:[[NSScreen mainScreen] depth]
                                      separate:YES
                                         alpha:YES];
    /* A gstate can be drawn from only in a context of the class that
     * defined it.  If the view is drawing elsewhere (printing, say),
     * blend the slow way. */
    if ([[[cache window] graphicsContext] class] == [ctx class]) {
      _blendCache = cache;
      [[[_blendCache window] contentView] lockFocus];
      _blendContext = [GSCurrentContext() retain];
      _blendGState = [_blendContext GSDefineGState];   /* 0: failed */
      [[[_blendCache window] contentView] unlockFocus];
      if (_blendGState == 0) [self _dropBlendCache];
    } else {
      [cache release];
    }
  }
  if (_blendCache == nil) {
    [rep drawInRect:dst
           fromRect:NSZeroRect
          operation:NSCompositeSourceOver
           fraction:1.0
     respectFlipped:YES
              hints:nil];
    return;
  }
  [[[_blendCache window] contentView] lockFocus];
  [rep draw];   /* copies every pixel, alpha included */
  [[[_blendCache window] contentView] unlockFocus];

  /* The cache is not flipped and we are: put its top row at y = 0. */
  [ctx saveGraphicsState];
  NSAffineTransform *flip = [NSAffineTransform transform];
  [flip translateXBy:0.0 yBy:bs.height];
  [flip scaleXBy:1.0 yBy:-1.0];
  [flip concat];
  [ctx GSdraw:_blendGState
      toPoint:NSZeroPoint
     fromRect:NSMakeRect(0.0, 0.0, bs.width, bs.height)
    operation:NSCompositeSourceOver
     fraction:1.0];
  [ctx restoreGraphicsState];
}

- (void)_dropBlendCache
{
  if (_blendCache == nil) return;
  if (_blendContext != nil && _blendGState != 0) {
    [_blendContext GSUndefineGState:_blendGState];
  }
  _blendGState = 0;
  DESTROY(_blendContext);
  DESTROY(_blendCache);
}


/* ------------------------------------------------- Event translation */

static uint32_t GSWK_ModsFromEvent(NSEvent *event)
{
  NSEventModifierFlags m = [event modifierFlags];
  uint32_t out = 0;
  if (m & NSEventModifierFlagControl)  out |= GS_WK_MOD_CTRL;
  if (m & NSEventModifierFlagShift)    out |= GS_WK_MOD_SHIFT;
  if (m & NSEventModifierFlagOption)   out |= GS_WK_MOD_ALT;
  if (m & NSEventModifierFlagCommand)  out |= GS_WK_MOD_META;
  return out;
}

static uint32_t GSWK_TimestampFromEvent(NSEvent *event)
{
  /* NSEvent timestamp is seconds since boot.  WPE wants milliseconds. */
  return (uint32_t)([event timestamp] * 1000.0);
}

- (NSPoint)_pointFromEvent:(NSEvent *)event
{
  NSPoint p = [self convertPoint:[event locationInWindow] fromView:nil];
  return p;
}

- (uint32_t)_modifiersForEvent:(NSEvent *)event
{
  return GSWK_ModsFromEvent(event) | _pressedButtons;
}

- (void)mouseMoved:(NSEvent *)event
{
  NSPoint p = [self _pointFromEvent:event];
  uint32_t m = [self _modifiersForEvent:event];
  GSWK_TRACE("mouseMoved %.0f,%.0f mods=0x%x pressed=0x%x", p.x, p.y, m, _pressedButtons);
  [_backend dispatchPointerMoveAt:p
                        modifiers:m
                        timestamp:GSWK_TimestampFromEvent(event)];
}

- (void)mouseDragged:(NSEvent *)event
{
  NSPoint p = [self _pointFromEvent:event];
  uint32_t m = [self _modifiersForEvent:event];
  uint32_t t = GSWK_TimestampFromEvent(event);
  GSWK_TRACE("mouseDragged %.0f,%.0f mods=0x%x ts=%u pressed=0x%x", p.x, p.y, m, t, _pressedButtons);
  [_backend dispatchPointerMoveAt:p
                        modifiers:m
                        timestamp:t];
  /* Drag-to-select emulation.  WPE WebKit binaries are typically
   * built with ENABLE_DRAG_SUPPORT=OFF (the CMake option literally
   * says "drag actions (including selection of text with mouse)"),
   * so motion events while LEFT is held never reach
   * EventHandler::handleMouseDraggedEvent in the engine.  We
   * reconstruct the behaviour here using JS: read the current
   * selection's anchor (set by WebKit during the mousedown that began
   * the drag) and extend the focus to whatever caret is under the new
   * cursor position. */
  if (_pressedButtons & GS_WK_MOD_BUTTON1) {
    [self _extendSelectionToViewPoint:p];
  }
}

- (void)_extendSelectionToViewPoint:(NSPoint)p
{
  NSString *js = [NSString stringWithFormat:
      @"(function(x,y){"
      @"var s=window.getSelection();"
      @"if(!s||!s.anchorNode)return;"
      @"var r=(document.caretRangeFromPoint?document.caretRangeFromPoint(x,y):null);"
      @"if(!r){if(document.caretPositionFromPoint){"
      @"var cp=document.caretPositionFromPoint(x,y);"
      @"if(!cp)return;"
      @"s.setBaseAndExtent(s.anchorNode,s.anchorOffset,cp.offsetNode,cp.offset);return;}"
      @"return;}"
      @"s.setBaseAndExtent(s.anchorNode,s.anchorOffset,r.startContainer,r.startOffset);"
      @"})(%d,%d);",
      (int)p.x, (int)p.y];
  [_backend evaluateJavaScript:js completion:NULL];
}

- (void)rightMouseDragged:(NSEvent *)event
{
  [self mouseMoved:event];
}

- (void)otherMouseDragged:(NSEvent *)event
{
  [self mouseMoved:event];
}

- (uint32_t)_buttonBitFor:(int)button
{
  switch (button) {
    case 1: return GS_WK_MOD_BUTTON1;
    case 2: return GS_WK_MOD_BUTTON2;
    case 3: return GS_WK_MOD_BUTTON3;
    default: return 0;
  }
}

- (void)_dispatchButton:(int)button pressed:(BOOL)pressed event:(NSEvent *)event
{
  uint32_t bit = [self _buttonBitFor:button];
  if (pressed) {
    _pressedButtons |= bit;
  } else {
    _pressedButtons &= ~bit;
  }
  NSPoint p = [self _pointFromEvent:event];
  uint32_t m = [self _modifiersForEvent:event];
  uint32_t t = GSWK_TimestampFromEvent(event);
  GSWK_TRACE("button=%d pressed=%d at %.0f,%.0f mods=0x%x ts=%u", button, pressed, p.x, p.y, m, t);
  [_backend dispatchPointerButton:button
                          pressed:pressed
                               at:p
                        modifiers:m
                        timestamp:t];
}

- (void)mouseDown:(NSEvent *)event
{
  [[self window] makeFirstResponder:self];
  [self _dispatchButton:1 pressed:YES event:event];
}

- (void)mouseUp:(NSEvent *)event
{
  [self _dispatchButton:1 pressed:NO event:event];
}

- (void)rightMouseDown:(NSEvent *)event
{
  /* Show our own context menu instead of forwarding to the engine.
   * WPE WebKit's context-menu support is GTK-widget-shaped and not
   * trivially adaptable to NSMenu, so we offer a minimal Apple-style
   * menu (Copy / Cut / Paste / Reload) sourced from our own
   * NSPasteboard bridge.  The mousedown is not forwarded to WPE. */
  [[self window] makeFirstResponder:self];
  NSMenu *menu = [self _makeContextMenu];
  if (menu != nil) {
    [NSMenu popUpContextMenu:menu withEvent:event forView:self];
  }
}

- (void)rightMouseUp:(NSEvent *)event
{
  (void)event;
}

- (NSMenu *)_makeContextMenu
{
  NSMenu *menu = [[[NSMenu alloc] initWithTitle:@""] autorelease];
  NSDictionary *info = _mouseTargetInfo;
  BOOL isLink     = [[info objectForKey:GSWebKitMouseTargetIsLink] boolValue];
  BOOL isImage    = [[info objectForKey:GSWebKitMouseTargetIsImage] boolValue];
  BOOL isEditable = [[info objectForKey:GSWebKitMouseTargetIsEditable] boolValue];
  BOOL isSelection= [[info objectForKey:GSWebKitMouseTargetIsSelection] boolValue];

  void (^addItem)(NSString *, SEL) = ^(NSString *title, SEL action) {
    NSMenuItem *it = [menu addItemWithTitle:title action:action keyEquivalent:@""];
    [it setTarget:self];
  };

  if (isLink) {
    addItem(@"Open Link in New Window", @selector(_contextOpenLinkInNewWindow:));
    addItem(@"Copy Link", @selector(_contextCopyLink:));
    [menu addItem:[NSMenuItem separatorItem]];
  }
  if (isImage) {
    addItem(@"Open Image in New Window", @selector(_contextOpenImageInNewWindow:));
    addItem(@"Copy Image URL", @selector(_contextCopyImageURL:));
    [menu addItem:[NSMenuItem separatorItem]];
  }
  if (isEditable) {
    addItem(@"Cut", @selector(_contextCut:));
    addItem(@"Copy", @selector(_contextCopy:));
    addItem(@"Paste", @selector(_contextPaste:));
    [menu addItem:[NSMenuItem separatorItem]];
  } else if (isSelection) {
    addItem(@"Copy", @selector(_contextCopy:));
    [menu addItem:[NSMenuItem separatorItem]];
  }
  /* Always-available actions */
  addItem(@"Reload", @selector(_contextReload:));
  addItem(@"Back", @selector(_contextBack:));
  addItem(@"Forward", @selector(_contextForward:));
  return menu;
}

- (void)_contextCut:(id)sender   { (void)sender; [self _performCutToPasteboard]; }
- (void)_contextCopy:(id)sender  { (void)sender; [self _performCopyToPasteboard]; }
- (void)_contextPaste:(id)sender { (void)sender; [self _performPasteFromPasteboard]; }
- (void)_contextReload:(id)sender { (void)sender; [self reload]; }
- (void)_contextBack:(id)sender { (void)sender; [self goBack]; }
- (void)_contextForward:(id)sender { (void)sender; [self goForward]; }

- (void)_contextCopyLink:(id)sender
{
  (void)sender;
  NSString *url = [_mouseTargetInfo objectForKey:GSWebKitMouseTargetLinkURL];
  if ([url length] == 0) return;
  NSPasteboard *pb = [NSPasteboard generalPasteboard];
  [pb declareTypes:[NSArray arrayWithObject:NSStringPboardType] owner:nil];
  [pb setString:url forType:NSStringPboardType];
}

- (void)_contextCopyImageURL:(id)sender
{
  (void)sender;
  NSString *url = [_mouseTargetInfo objectForKey:GSWebKitMouseTargetImageURL];
  if ([url length] == 0) return;
  NSPasteboard *pb = [NSPasteboard generalPasteboard];
  [pb declareTypes:[NSArray arrayWithObject:NSStringPboardType] owner:nil];
  [pb setString:url forType:NSStringPboardType];
}

- (void)_contextOpenLinkInNewWindow:(id)sender
{
  (void)sender;
  NSString *url = [_mouseTargetInfo objectForKey:GSWebKitMouseTargetLinkURL];
  if ([url length] == 0) return;
  [self _openInNewWindow:url];
}

- (void)_contextOpenImageInNewWindow:(id)sender
{
  (void)sender;
  NSString *url = [_mouseTargetInfo objectForKey:GSWebKitMouseTargetImageURL];
  if ([url length] == 0) return;
  [self _openInNewWindow:url];
}

- (void)_openInNewWindow:(NSString *)urlString
{
  /* Delegate to UIDelegate's createWebViewWithConfiguration:... if
   * present; otherwise fall back to loading the URL in this view. */
  WKWebViewConfiguration *cfg = [[_configuration copy] autorelease];
  if ([_UIDelegate respondsToSelector:
          @selector(webView:createWebViewWithConfiguration:forNavigationAction:windowFeatures:)]) {
    NSURL *url = [NSURL URLWithString:urlString];
    if (url == nil) return;
    NSURLRequest *req = [NSURLRequest requestWithURL:url];
    WKNavigationAction *act =
        [[[WKNavigationAction alloc] _initWithRequest:req
                                       navigationType:WKNavigationTypeLinkActivated
                                          sourceFrame:nil
                                          targetFrame:nil] autorelease];
    WKWebView *newView = [_UIDelegate webView:self
                createWebViewWithConfiguration:cfg
                           forNavigationAction:act
                                windowFeatures:nil];
    if (newView != nil) {
      [newView loadRequest:req];
      return;
    }
  }
  /* Fallback */
  NSURL *url = [NSURL URLWithString:urlString];
  if (url == nil) return;
  [self loadRequest:[NSURLRequest requestWithURL:url]];
}

- (void)otherMouseDown:(NSEvent *)event
{
  [self _dispatchButton:2 pressed:YES event:event];
}

- (void)otherMouseUp:(NSEvent *)event
{
  [self _dispatchButton:2 pressed:NO event:event];
}

- (void)scrollWheel:(NSEvent *)event
{
  /* AppKit deltas are in lines/points with arbitrary scaling.  We feed
   * them through roughly 1:1 — refine if needed. */
  CGFloat dx = [event deltaX];
  CGFloat dy = [event deltaY];
  [_backend dispatchScrollAt:[self _pointFromEvent:event]
                      deltaX:(double)(dx * 20.0)
                      deltaY:(double)(dy * 20.0)
                   modifiers:GSWK_ModsFromEvent(event)
                   timestamp:GSWK_TimestampFromEvent(event)];
}

static uint32_t GSWK_KeysymFromEvent(NSEvent *event)
{
  NSString *chars = [event charactersIgnoringModifiers];
  if ([chars length] == 0) {
    return 0;
  }
  unichar c = [chars characterAtIndex:0];
  switch (c) {
    case NSUpArrowFunctionKey:    return GS_WKKEY_Up;
    case NSDownArrowFunctionKey:  return GS_WKKEY_Down;
    case NSLeftArrowFunctionKey:  return GS_WKKEY_Left;
    case NSRightArrowFunctionKey: return GS_WKKEY_Right;
    case NSPageUpFunctionKey:     return GS_WKKEY_PageUp;
    case NSPageDownFunctionKey:   return GS_WKKEY_PageDown;
    case NSHomeFunctionKey:       return GS_WKKEY_Home;
    case NSEndFunctionKey:        return GS_WKKEY_End;
    case NSDeleteCharacter:       /* 0x7f, Apple's "delete" key */
    case 0x08:                    return GS_WKKEY_BackSpace;
    case 0x09:                    return GS_WKKEY_Tab;
    case NSBackTabCharacter:      return GS_WKKEY_Tab;   /* Shift-Tab; the event has Shift set */
    case 0x0d:
    case 0x03:                    return GS_WKKEY_Return;
    case 0x1b:                    return GS_WKKEY_Escape;
    case NSDeleteFunctionKey:     return GS_WKKEY_Delete;
    case NSInsertFunctionKey:     return GS_WKKEY_Insert;
    case NSF1FunctionKey:  case NSF2FunctionKey:  case NSF3FunctionKey:
    case NSF4FunctionKey:  case NSF5FunctionKey:  case NSF6FunctionKey:
    case NSF7FunctionKey:  case NSF8FunctionKey:  case NSF9FunctionKey:
    case NSF10FunctionKey: case NSF11FunctionKey: case NSF12FunctionKey:
      return GS_WKKEY_F1 + (uint32_t)(c - NSF1FunctionKey);
    default:
      /* Printable ASCII: keysym == ASCII. */
      if (c >= 0x20 && c < 0x7f) {
        return (uint32_t)c;
      }
      /* Non-ASCII Unicode: X11 keysyms in the range 0x01000100..
       * 0x0110FFFF are direct Unicode codepoints (X11R6+ convention).
       * Lets users type accented Latin, Cyrillic, Greek etc.
       * without an IME.  Input methods (CJK composition) come
       * through NSTextInputClient below. */
      if (c >= 0x80 && c < NSF1FunctionKey) {
        return 0x01000000u | (uint32_t)c;
      }
      return 0;
  }
}

- (void)keyDown:(NSEvent *)event
{
  /* Ctrl+V / Ctrl+C / Ctrl+X are intercepted and bridged to
   * NSPasteboard, because Debian's libwpewebkit ships without a
   * working pasteboard backend (libwpe's _wpe_pasteboard_interface
   * isn't exported by WPEBackend-FDO).  The engine's built-in
   * paste/copy/cut paths would otherwise see an empty clipboard. */
  NSString *raw = [event characters];
  NSEventModifierFlags mods = [event modifierFlags];
  unichar c = [raw length] > 0 ? [raw characterAtIndex:0] : 0;
  GSWK_TRACE("keyDown chars=%@ char0=0x%x mods=0x%lx",
             raw, (unsigned)c, (unsigned long)mods);
  /* Match either Ctrl or Cmd, since Apple convention is Cmd-V while
   * Linux/GNUstep users press Ctrl-V. */
  BOOL clipModifier = (mods & NSEventModifierFlagControl)
                   || (mods & NSEventModifierFlagCommand);
  if (clipModifier && (c == 'v' || c == 'V' || c == 22)) {
    [self _performPasteFromPasteboard];
    return;
  }
  if (clipModifier && (c == 'c' || c == 'C' || c == 3)) {
    [self _performCopyToPasteboard];
    return;
  }
  if (clipModifier && (c == 'x' || c == 'X' || c == 24)) {
    [self _performCutToPasteboard];
    return;
  }

  /* The GNUstep input server (XIM) delivers an input method's
   * committed text as one key event whose characters are the whole
   * string.  A keysym carries one character, so commit the string
   * through the input method context instead. */
  if ([raw length] > 1 && !clipModifier) {
    [self insertText:raw replacementRange:NSMakeRange(NSNotFound, 0)];
    return;
  }

  uint32_t keysym = GSWK_KeysymFromEvent(event);
  if (keysym != 0) {
    [_backend dispatchKeyCode:keysym
                       pressed:YES
                     modifiers:GSWK_ModsFromEvent(event)
                     timestamp:GSWK_TimestampFromEvent(event)];
    if (keysym == GS_WKKEY_Tab
        && !(mods & (NSEventModifierFlagControl | NSEventModifierFlagOption
                     | NSEventModifierFlagCommand))) {
      [self _leavePageIfTabbedOut:(mods & NSEventModifierFlagShift) != 0];
    }
  }
}

/* After Tab (or Shift-Tab) goes past the page's last (or first) focusable
 * element, the page gives up its focus, and the key view loop goes on.
 * WPE doesn't report that, so ask the page.  The question can overtake
 * the key, which waits for WebKit to finish with earlier ones: ask a few
 * times, for a third of a second. */
- (void)_leavePageIfTabbedOut:(BOOL)backwards
{
  [self _forgetTab];
  _tabBackwards = backwards;
  _tabChecks = 5;
  [self _checkTabbedOutSoon];
}

/* Stops checking after the last Tab, and ignores any answer to come. */
- (void)_forgetTab
{
  [NSObject cancelPreviousPerformRequestsWithTarget:self
                                           selector:@selector(_checkTabbedOut:)
                                             object:nil];
  _tabOperation++;
  _tabChecks = 0;
}

- (void)_checkTabbedOutSoon
{
  [self performSelector:@selector(_checkTabbedOut:) withObject:nil afterDelay:0.06];
}

- (void)_checkTabbedOut:(id)unused
{
  (void)unused;
  if (_tabChecks <= 0 || [[self window] firstResponder] != self) return;
  _tabChecks--;
  NSUInteger operation = _tabOperation;
  BOOL backwards = _tabBackwards;
  [self evaluateJavaScript:@"String(document.hasFocus())"
         completionHandler:^(id result, NSError *error) {
    if (operation != _tabOperation) return;
    if (error != nil || [[self window] firstResponder] != self) return;
    if (![result isEqual:@"false"]) {
      [NSObject cancelPreviousPerformRequestsWithTarget:self
                                               selector:@selector(_checkTabbedOut:)
                                                 object:nil];
      [self _checkTabbedOutSoon];
      return;
    }
    [self _forgetTab];
    if (backwards) {
      [[self window] selectKeyViewPrecedingView:self];
    } else {
      [[self window] selectKeyViewFollowingView:self];
    }
  }];
}

/* NSTextInputClient: an input method's composition (marked text)
 * and committed text, fed to WebKit's input method context.  WebKit
 * shows the marked text in the focused field, underlined, and fires
 * compositionstart / compositionupdate / compositionend. */

static NSString *GSWK_PlainString(id string)
{
  if ([string isKindOfClass:[NSAttributedString class]]) return [string string];
  if ([string isKindOfClass:[NSString class]]) return string;
  return @"";
}

- (void)insertText:(id)string replacementRange:(NSRange)replacementRange
{
  (void)replacementRange;
  [_backend commitText:GSWK_PlainString(string)];
}

- (void)insertText:(id)string
{
  [self insertText:string replacementRange:NSMakeRange(NSNotFound, 0)];
}

- (void)setMarkedText:(id)string
        selectedRange:(NSRange)selectedRange
     replacementRange:(NSRange)replacementRange
{
  (void)replacementRange;
  NSString *s = GSWK_PlainString(string);
  NSUInteger cursor = (selectedRange.location == NSNotFound) ? [s length] : NSMaxRange(selectedRange);
  [_backend setMarkedText:s cursor:cursor];
}

- (void)setMarkedText:(id)string selectedRange:(NSRange)selectedRange
{
  [self setMarkedText:string selectedRange:selectedRange
     replacementRange:NSMakeRange(NSNotFound, 0)];
}

- (void)unmarkText
{
  /* Accept the composition as it stands. */
  NSString *marked = [_backend markedText];
  if ([marked length] > 0) [_backend commitText:marked];
}

- (BOOL)hasMarkedText
{
  return [[_backend markedText] length] > 0;
}

- (NSRange)markedRange
{
  NSUInteger n = [[_backend markedText] length];
  return n > 0 ? NSMakeRange(0, n) : NSMakeRange(NSNotFound, 0);
}

- (NSRange)selectedRange
{
  return NSMakeRange(NSNotFound, 0);   /* the page's text isn't mirrored here */
}

- (NSArray *)validAttributesForMarkedText
{
  return [NSArray array];
}

- (NSAttributedString *)attributedSubstringForProposedRange:(NSRange)range
                                                actualRange:(NSRangePointer)actualRange
{
  (void)range;
  if (actualRange) *actualRange = NSMakeRange(NSNotFound, 0);
  return nil;
}

- (NSUInteger)characterIndexForPoint:(NSPoint)point
{
  (void)point;
  return NSNotFound;
}

/* Where the input method should put its candidate window: the caret
 * WebKit last reported, in screen coordinates. */
- (NSRect)firstRectForCharacterRange:(NSRange)range actualRange:(NSRangePointer)actualRange
{
  if (actualRange) *actualRange = range;
  NSRect r = [_backend caretRect];
  if (r.size.height <= 0) r.size.height = 1;
  r = [self convertRect:r toView:nil];
  NSWindow *w = [self window];
  if (w != nil) r.origin = [w convertBaseToScreen:r.origin];
  return r;
}

- (void)doCommandBySelector:(SEL)selector
{
  (void)selector;
}

/* Standard responder-chain selectors so Edit-menu items wired with
 * cut: / copy: / paste: routes also use our clipboard plumbing. */
- (void)cut:(id)sender   { (void)sender; [self _performCutToPasteboard]; }
- (void)copy:(id)sender  { (void)sender; [self _performCopyToPasteboard]; }
- (void)paste:(id)sender { (void)sender; [self _performPasteFromPasteboard]; }

- (BOOL)validateMenuItem:(NSMenuItem *)item
{
  /* Always enable Cut / Copy / Paste while this view is focused. */
  SEL action = [item action];
  if (action == @selector(cut:) || action == @selector(copy:)
      || action == @selector(paste:)) {
    return YES;
  }
  return YES;
}

- (void)_performPasteFromPasteboard
{
  NSPasteboard *pb = [NSPasteboard generalPasteboard];
  NSArray *types = [pb types];
  NSString *text = [pb stringForType:NSStringPboardType];
  fprintf(stderr, "WKWV paste: types=%s textLen=%lu\n",
          [[types description] UTF8String] ?: "(nil)",
          (unsigned long)[text length]);
  fflush(stderr);
  if ([text length] == 0) {
    /* Fallback: NSPasteboard via gpbs might be out of sync with the
     * X11 CLIPBOARD selection (different selection-owner timing in
     * X11/Wayland mixed setups).  Read CLIPBOARD directly via xclip
     * as a last resort. */
    text = [self _readX11ClipboardFallback];
    fprintf(stderr, "WKWV paste fallback len=%lu\n", (unsigned long)[text length]);
    fflush(stderr);
    if ([text length] == 0) return;
  }
  /* Encode the text as a JS string literal.  JSON.stringify on a
   * temporary array gives us reliable escaping. */
  NSData *jsonData = [NSJSONSerialization dataWithJSONObject:[NSArray arrayWithObject:text]
                                                     options:0
                                                       error:NULL];
  NSString *jsonArr = [[[NSString alloc] initWithData:jsonData
                                              encoding:NSUTF8StringEncoding] autorelease];
  /* Strip the wrapping [ and ] to leave just the JS-escaped string. */
  if ([jsonArr length] < 2) return;
  NSString *jsString = [jsonArr substringWithRange:NSMakeRange(1, [jsonArr length] - 2)];

  NSString *js = [NSString stringWithFormat:
      @"(function(t){"
      @"var el=document.activeElement;"
      @"if(!el)return false;"
      @"var tag=(el.tagName||'').toUpperCase();"
      @"if(tag==='INPUT'||tag==='TEXTAREA'){"
        @"var s=el.selectionStart,e=el.selectionEnd;"
        @"if(s==null){s=el.value.length;e=el.value.length;}"
        @"el.value=el.value.slice(0,s)+t+el.value.slice(e);"
        @"el.selectionStart=el.selectionEnd=s+t.length;"
        @"el.dispatchEvent(new Event('input',{bubbles:true}));"
        @"el.dispatchEvent(new Event('change',{bubbles:true}));"
        @"return true;"
      @"}"
      @"return document.execCommand('insertText',false,t);"
      @"})(%@);", jsString];
  [_backend evaluateJavaScript:js completion:NULL];
}

- (void)_performCopyToPasteboard
{
  [_backend evaluateJavaScript:
      @"(function(){"
      @"var el=document.activeElement,tag=(el&&el.tagName||'').toUpperCase();"
      @"if(tag==='INPUT'||tag==='TEXTAREA'){"
        @"return el.value.substring(el.selectionStart,el.selectionEnd);"
      @"}"
      @"return window.getSelection().toString();"
      @"})();"
            completion:^(id result, NSError *err) {
    if (err != nil || ![result isKindOfClass:[NSString class]]) return;
    NSString *text = result;
    if ([text length] == 0) return;
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    [pb declareTypes:[NSArray arrayWithObject:NSStringPboardType] owner:nil];
    [pb setString:text forType:NSStringPboardType];
  }];
}

- (NSString *)_readX11ClipboardFallback
{
  /* Shell out to xclip; cheap, single-shot, and avoids us implementing
   * the X11 selection protocol in-process.  If xclip is missing or
   * the selection is empty, returns nil/empty. */
  NSTask *task = [[[NSTask alloc] init] autorelease];
  [task setLaunchPath:@"/usr/bin/xclip"];
  [task setArguments:[NSArray arrayWithObjects:@"-selection", @"clipboard", @"-o", nil]];
  NSPipe *out = [NSPipe pipe];
  [task setStandardOutput:out];
  [task setStandardError:[NSPipe pipe]];
  NS_DURING
    [task launch];
    [task waitUntilExit];
  NS_HANDLER
    return nil;
  NS_ENDHANDLER
  NSData *data = [[out fileHandleForReading] readDataToEndOfFile];
  if ([data length] == 0) return nil;
  return [[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] autorelease];
}

- (void)_performCutToPasteboard
{
  [_backend evaluateJavaScript:
      @"(function(){"
      @"var el=document.activeElement,tag=(el&&el.tagName||'').toUpperCase();"
      @"var t='';"
      @"if(tag==='INPUT'||tag==='TEXTAREA'){"
        @"var s=el.selectionStart,e=el.selectionEnd;"
        @"t=el.value.substring(s,e);"
        @"if(t){el.value=el.value.slice(0,s)+el.value.slice(e);"
        @"el.selectionStart=el.selectionEnd=s;"
        @"el.dispatchEvent(new Event('input',{bubbles:true}));"
        @"el.dispatchEvent(new Event('change',{bubbles:true}));}"
      @"}else{"
        @"t=window.getSelection().toString();"
        @"if(t)document.execCommand('delete');"
      @"}"
      @"return t;"
      @"})();"
            completion:^(id result, NSError *err) {
    if (err != nil || ![result isKindOfClass:[NSString class]]) return;
    NSString *text = result;
    if ([text length] == 0) return;
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    [pb declareTypes:[NSArray arrayWithObject:NSStringPboardType] owner:nil];
    [pb setString:text forType:NSStringPboardType];
  }];
}

- (void)keyUp:(NSEvent *)event
{
  uint32_t keysym = GSWK_KeysymFromEvent(event);
  if (keysym != 0) {
    [_backend dispatchKeyCode:keysym
                       pressed:NO
                     modifiers:GSWK_ModsFromEvent(event)
                     timestamp:GSWK_TimestampFromEvent(event)];
  }
}

/* Modifier-only keypresses (Shift, Control, Alt) don't produce
 * -keyDown:/-keyUp: events; they come through -flagsChanged: instead.
 * Some web content (game keyboard handlers, IME triggers, modifier-
 * aware shortcut detection) needs to see these as key events.
 *
 * Note: do not override -performKeyEquivalent: here.  When this view
 * is the first responder, AppKit also routes the keyDown: path to us
 * for menu key-equivalents like Cmd+V; intercepting flagsChanged is
 * safe but we must explicitly fall through to super for menu
 * key-equivalent matching. */
- (void)flagsChanged:(NSEvent *)event
{
  static NSEventModifierFlags prevMods = 0;
  NSEventModifierFlags now = [event modifierFlags];
  NSEventModifierFlags changed = now ^ prevMods;
  uint32_t timestamp = GSWK_TimestampFromEvent(event);
  uint32_t mods = GSWK_ModsFromEvent(event);

  struct { NSEventModifierFlags flag; uint32_t keysym; } table[] = {
    { NSEventModifierFlagShift,   GS_WKKEY_Shift_L },
    { NSEventModifierFlagControl, GS_WKKEY_Control_L },
    { NSEventModifierFlagOption,  GS_WKKEY_Alt_L },
    { NSEventModifierFlagCommand, GS_WKKEY_Meta_L },
  };
  for (unsigned i = 0; i < sizeof(table)/sizeof(table[0]); i++) {
    if (changed & table[i].flag) {
      BOOL pressed = (now & table[i].flag) != 0;
      [_backend dispatchKeyCode:table[i].keysym
                        pressed:pressed
                      modifiers:mods
                      timestamp:timestamp];
    }
  }
  prevMods = now;
  /* Ensure the event continues up the responder chain so AppKit's
   * menu-key-equivalent matching for Cmd+C / Cmd+V still runs. */
  [super flagsChanged:event];
}


/* ----------------------------------------------------------- Loading */

- (WKNavigation *)_makeNavigationForRequest:(NSURLRequest *)request
{
  uint64_t ident = ++_navigationCounter;
  [_currentNavigation release];
  _currentNavigation = [[WKNavigation alloc] _initWithRequest:request
                                                    identifier:ident];
  return _currentNavigation;
}

- (WKNavigation *)loadRequest:(NSURLRequest *)request
{
  if (request == nil) return nil;
  WKNavigation *nav = [self _makeNavigationForRequest:request];
  [_backend loadURL:[request URL]];
  return nav;
}

- (WKNavigation *)loadHTMLString:(NSString *)string baseURL:(NSURL *)baseURL
{
  if (string == nil) return nil;
  NSURLRequest *fakeReq = (baseURL != nil)
      ? [NSURLRequest requestWithURL:baseURL]
      : nil;
  WKNavigation *nav = [self _makeNavigationForRequest:fakeReq];
  [_backend loadHTMLString:string baseURL:baseURL];
  return nav;
}

- (WKNavigation *)loadData:(NSData *)data
                  MIMEType:(NSString *)MIMEType
     characterEncodingName:(NSString *)characterEncodingName
                   baseURL:(NSURL *)baseURL
{
  /* Falls back to load-html if MIME type is HTML-ish; otherwise data:
   * URL.  Good enough for v1. */
  if ([MIMEType hasPrefix:@"text/html"] || [MIMEType hasPrefix:@"application/xhtml"]) {
    NSStringEncoding enc = NSUTF8StringEncoding;
    if ([characterEncodingName length] > 0) {
      NSString *lc = [characterEncodingName lowercaseString];
      if ([lc isEqualToString:@"utf-8"] || [lc isEqualToString:@"utf8"]) {
        enc = NSUTF8StringEncoding;
      } else if ([lc isEqualToString:@"utf-16"] || [lc isEqualToString:@"utf16"]) {
        enc = NSUTF16StringEncoding;
      } else if ([lc isEqualToString:@"iso-8859-1"]
                 || [lc isEqualToString:@"latin1"]) {
        enc = NSISOLatin1StringEncoding;
      } else if ([lc isEqualToString:@"us-ascii"] || [lc isEqualToString:@"ascii"]) {
        enc = NSASCIIStringEncoding;
      }
      /* Unrecognised encoding names fall through to UTF-8 which is the
       * web's overwhelmingly dominant case. */
    }
    NSString *html = [[[NSString alloc] initWithData:data encoding:enc] autorelease];
    return [self loadHTMLString:html baseURL:baseURL];
  }
  NSString *b64 = [data base64EncodedStringWithOptions:0];
  NSString *uri = [NSString stringWithFormat:@"data:%@;base64,%@", MIMEType, b64];
  NSURL    *url = [NSURL URLWithString:uri];
  return [self loadRequest:[NSURLRequest requestWithURL:url]];
}

- (WKNavigation *)loadFileURL:(NSURL *)URL
        allowingReadAccessToURL:(NSURL *)readAccessURL
{
  (void)readAccessURL;
  return [self loadRequest:[NSURLRequest requestWithURL:URL]];
}

- (WKNavigation *)reload
{
  [_backend reload];
  return [self _makeNavigationForRequest:nil];
}

- (WKNavigation *)reloadFromOrigin
{
  [_backend reloadFromOrigin];
  return [self _makeNavigationForRequest:nil];
}

- (void)stopLoading
{
  /* Responses already answered Download are kept: WebKit still starts
   * their downloads after a stop, and each must reach its response's
   * didBecomeDownload.  The next navigation drops any left over. */
  [_backend stopLoading];
}

- (BOOL)canGoBack
{
  return [_backend canGoBack];
}

- (BOOL)canGoForward
{
  return [_backend canGoForward];
}

- (WKNavigation *)goBack
{
  if (![self canGoBack]) return nil;
  [_backend goBack];
  return [self _makeNavigationForRequest:nil];
}

- (WKNavigation *)goForward
{
  if (![self canGoForward]) return nil;
  [_backend goForward];
  return [self _makeNavigationForRequest:nil];
}

- (WKNavigation *)goToBackForwardListItem:(WKBackForwardListItem *)item
{
  /* v1 does not support arbitrary list-item navigation through the
   * WPE bridge; honour the call by treating it as no-op. */
  (void)item;
  return nil;
}


/* ----------------------------------------------------------- Eval JS */

- (void)evaluateJavaScript:(NSString *)javaScriptString
         completionHandler:(void (^)(id, NSError *))completionHandler
{
  [_backend evaluateJavaScript:javaScriptString completion:completionHandler];
}

- (void)evaluateJavaScript:(NSString *)javaScriptString
                   inFrame:(WKFrameInfo *)frame
            inContentWorld:(WKContentWorld *)contentWorld
         completionHandler:(void (^)(id, NSError *))completionHandler
{
  /* Frame/world targeting is not yet propagated to the WPE backend; we
   * always evaluate in the page world's main frame. */
  (void)frame; (void)contentWorld;
  [_backend evaluateJavaScript:javaScriptString completion:completionHandler];
}

/* Crop src (32-bit RGBA, rows top-down) to the pixel rect
 * (cx, cy, cw, ch) and box-filter it to outW x outH pixels. */
static NSBitmapImageRep *GSWKCropScale(NSBitmapImageRep *src,
                                       NSInteger cx, NSInteger cy,
                                       NSInteger cw, NSInteger ch,
                                       NSInteger outW, NSInteger outH)
{
  NSBitmapImageRep *dst = [[[NSBitmapImageRep alloc]
      initWithBitmapDataPlanes:NULL
                    pixelsWide:outW
                    pixelsHigh:outH
                 bitsPerSample:8
               samplesPerPixel:4
                      hasAlpha:YES
                      isPlanar:NO
                colorSpaceName:NSDeviceRGBColorSpace
                  bitmapFormat:0
                   bytesPerRow:outW * 4
                  bitsPerPixel:32] autorelease];
  const uint8_t *sp = [src bitmapData];
  NSInteger sstride = [src bytesPerRow];
  uint8_t *dp = [dst bitmapData];
  NSInteger dstride = [dst bytesPerRow];
  double fx = (double)cw / (double)outW;
  double fy = (double)ch / (double)outH;
  NSInteger x, y;
  for (y = 0; y < outH; y++) {
    NSInteger y0 = cy + (NSInteger)(y * fy);
    NSInteger y1 = cy + (NSInteger)((y + 1) * fy);
    if (y1 <= y0) y1 = y0 + 1;
    for (x = 0; x < outW; x++) {
      NSInteger x0 = cx + (NSInteger)(x * fx);
      NSInteger x1 = cx + (NSInteger)((x + 1) * fx);
      if (x1 <= x0) x1 = x0 + 1;
      unsigned long sum[4] = {0, 0, 0, 0};
      NSInteger n = 0, yy, xx;
      for (yy = y0; yy < y1; yy++) {
        const uint8_t *row = sp + yy * sstride;
        for (xx = x0; xx < x1; xx++) {
          const uint8_t *p = row + xx * 4;
          sum[0] += p[0]; sum[1] += p[1]; sum[2] += p[2]; sum[3] += p[3];
          n++;
        }
      }
      uint8_t *q = dp + y * dstride + x * 4;
      q[0] = (uint8_t)(sum[0] / n); q[1] = (uint8_t)(sum[1] / n);
      q[2] = (uint8_t)(sum[2] / n); q[3] = (uint8_t)(sum[3] / n);
    }
  }
  return dst;
}

- (void)takeSnapshotWithConfiguration:(WKSnapshotConfiguration *)config
                     completionHandler:(void (^)(NSImage *, NSError *))completionHandler
{
  if (completionHandler == nil) return;
  [self _updateActivity];
  if (_toldVisible && !_isSettling && [self _isOnScreen]) {
    [self _snapshotLastFrame:config completionHandler:completionHandler];
    return;
  }
  /* The page isn't on screen, or only just is: it hasn't been painting,
   * so its last frame is out of date, or there is none.  Have it paint,
   * as if visible. */
  _GSWKPendingSnapshot *p = [[[_GSWKPendingSnapshot alloc] init] autorelease];
  p->configuration = [config copy];
  p->handler = [completionHandler copy];
  p->asked = GSWKNow();
  if (_pendingSnapshots == nil) _pendingSnapshots = [[NSMutableArray alloc] init];
  [_pendingSnapshots addObject:p];
  [self _updateActivity];
  if ([_pendingSnapshots count] == 1) [self _scheduleSnapshots];
}

static NSArray *
GSWKAllModes(void)
{
  return [NSArray arrayWithObjects:NSDefaultRunLoopMode, NSRunLoopCommonModes,
                                   NSModalPanelRunLoopMode, NSEventTrackingRunLoopMode, nil];
}

/* Answers a pending snapshot as soon as one is ready, or the oldest
 * has waited 1 s.  That has its own timer (which retains the view), so
 * that snapshots are answered even while the pump can't run: when the
 * app waits for one in a delegate method the pump called. */
- (void)_scheduleSnapshots
{
  [NSObject cancelPreviousPerformRequestsWithTarget:self
                                           selector:@selector(_answerSnapshots)
                                             object:nil];
  if ([_pendingSnapshots count] == 0) return;
  _GSWKPendingSnapshot *oldest = [_pendingSnapshots objectAtIndex:0];
  NSTimeInterval delay = oldest->asked + 1.0 - GSWKNow();
  _GSWKPendingSnapshot *p;
  NSEnumerator *e = [_pendingSnapshots objectEnumerator];
  while ((p = [e nextObject]) != nil) {
    if (p->painted) delay = 0;
  }
  [self performSelector:@selector(_answerSnapshots)
             withObject:nil
             afterDelay:MAX(delay, 0)
                inModes:GSWKAllModes()];
}

- (void)_startSettling
{
  _settleStart = GSWKNow();
  _firstPaint = _lastPaint = 0;
  _isSettling = YES;
}

/* The first frame after the page wakes, or after a snapshot is asked
 * for, can still show what the page showed before.  So wait for a pause
 * in the painting, though not long if the page is animated, and at most
 * 1 s: a page with nothing new to paint may send no frame.  Each
 * snapshot waits for itself, because the page may have changed since
 * the one before it was asked for. */
static BOOL
GSWKHasPainted(NSTimeInterval first, NSTimeInterval last, NSTimeInterval now)
{
  return first != 0 && (now - last >= 0.1 || now - first >= 0.3);
}

- (void)_settleIfPainted
{
  if (!_isSettling && [_pendingSnapshots count] == 0) return;
  NSTimeInterval now = GSWKNow();
  if (GSWKHasPainted(_firstPaint, _lastPaint, now) || now - _settleStart >= 1.0) {
    _isSettling = NO;
  }
  BOOL more = NO;
  _GSWKPendingSnapshot *p;
  NSEnumerator *e = [_pendingSnapshots objectEnumerator];
  while ((p = [e nextObject]) != nil) {
    if (p->painted || !GSWKHasPainted(p->firstPaint, _lastPaint, now)) continue;
    p->painted = more = YES;
  }
  /* Not from here: the pump can't run again until we return, and the
   * snapshots' handlers may run the run loop. */
  if (more) [self _scheduleSnapshots];
}

/* Answers one, and schedules the rest first: its handler may ask for
 * more, run the run loop until another is answered, or raise. */
- (void)_answerSnapshots
{
  NSTimeInterval now = GSWKNow();
  _GSWKPendingSnapshot *p, *ready = nil;
  NSEnumerator *e = [_pendingSnapshots objectEnumerator];
  while (ready == nil && (p = [e nextObject]) != nil) {
    if (p->painted || now - p->asked >= 1.0) ready = [[p retain] autorelease];
  }
  if (ready != nil) [_pendingSnapshots removeObjectIdenticalTo:ready];
  [self _scheduleSnapshots];
  if (ready == nil) return;   /* the timer was early */
  if ([_pendingSnapshots count] == 0) _isSettling = NO;
  [self _updateActivity];
  [self _snapshotLastFrame:ready->configuration completionHandler:ready->handler];
}

- (void)_snapshotLastFrame:(WKSnapshotConfiguration *)config
         completionHandler:(void (^)(NSImage *, NSError *))completionHandler
{
  /* The latest frame the engine delivered: the visible viewport.
   * config.rect (view coordinates, top-left origin; empty = the whole
   * view) crops it, and config.snapshotWidth (points; 0 = the rect's
   * width) scales the result, keeping its aspect ratio.
   * afterScreenUpdates is not honoured: the frame is the last one
   * painted. */
  NSBitmapImageRep *rep = [_backend takeCurrentFrame];
  NSString *problem = nil;
  if (rep == nil) problem = @"No frame available yet";
  else if ([rep bitsPerPixel] != 32 || [rep isPlanar]) problem = @"Unexpected frame format";

  NSRect bounds = [self bounds];
  NSRect r = (config != nil) ? [config rect] : NSZeroRect;
  if (problem == nil) {
    if (NSIsEmptyRect(r)) r = bounds;
    r = NSIntersectionRect(r, bounds);
    if (NSIsEmptyRect(r) || NSIsEmptyRect(bounds)) problem = @"The snapshot rect is outside the view";
  }
  if (problem != nil) {
    if (completionHandler) completionHandler(nil,
        [NSError errorWithDomain:WKErrorDomain code:WKErrorUnknown
                        userInfo:[NSDictionary dictionaryWithObject:problem
                                                             forKey:NSLocalizedDescriptionKey]]);
    return;
  }

  /* Points to frame pixels (the frame can lag a resize by one paint). */
  double sx = (double)[rep pixelsWide] / bounds.size.width;
  double sy = (double)[rep pixelsHigh] / bounds.size.height;
  NSInteger cx = (NSInteger)floor((r.origin.x - bounds.origin.x) * sx);
  NSInteger cy = (NSInteger)floor((r.origin.y - bounds.origin.y) * sy);
  NSInteger cw = (NSInteger)ceil(r.size.width * sx);
  NSInteger ch = (NSInteger)ceil(r.size.height * sy);
  if (cx + cw > [rep pixelsWide]) cw = [rep pixelsWide] - cx;
  if (cy + ch > [rep pixelsHigh]) ch = [rep pixelsHigh] - cy;

  CGFloat width = (config != nil && [config snapshotWidth] > 0) ? [config snapshotWidth] : r.size.width;
  NSSize outSize = NSMakeSize(width, r.size.height * width / r.size.width);
  NSInteger outW = (NSInteger)lround(outSize.width * sx);
  NSInteger outH = (NSInteger)lround(outSize.height * sy);
  if (outW < 1) outW = 1;
  if (outH < 1) outH = 1;

  NSBitmapImageRep *out = rep;
  if (cx != 0 || cy != 0 || cw != [rep pixelsWide] || ch != [rep pixelsHigh]
      || outW != cw || outH != ch) {
    out = GSWKCropScale(rep, cx, cy, cw, ch, outW, outH);
  }
  [out setSize:outSize];
  NSImage *img = [[[NSImage alloc] initWithSize:outSize] autorelease];
  [img addRepresentation:out];
  if (completionHandler) completionHandler(img, nil);
}

- (void)createPDFWithConfiguration:(WKPDFConfiguration *)config
                  completionHandler:(void (^)(NSData *, NSError *))completionHandler
{
  (void)config;
  /* WPE WebKit doesn't expose PDF rendering in its public API (it's a
   * GTK-port-only feature in 2.48).  Report not-supported. */
  NSError *err = [NSError errorWithDomain:WKErrorDomain
                                     code:WKErrorUnknown
                                 userInfo:[NSDictionary dictionaryWithObject:
                                            @"PDF export is not supported by the WPE backend"
                                                                       forKey:NSLocalizedDescriptionKey]];
  if (completionHandler) completionHandler(nil, err);
}

- (NSPrintOperation *)printOperationWithPrintInfo:(NSPrintInfo *)printInfo
{
  (void)printInfo;
  /* Same situation as PDF.  Returning nil is the documented
   * not-supported answer; callers should check and degrade
   * gracefully. */
  return nil;
}

- (void)findString:(NSString *)string
     configuration:(WKFindConfiguration *)configuration
 completionHandler:(void (^)(WKFindResult *))completionHandler
{
  [self findString:string
 withConfiguration:configuration
 completionHandler:completionHandler];
}

- (void)findString:(NSString *)string
 withConfiguration:(WKFindConfiguration *)configuration
 completionHandler:(void (^)(WKFindResult *))completionHandler
{
  BOOL backwards     = [configuration backwards];
  BOOL caseSensitive = [configuration caseSensitive];
  BOOL wraps         = (configuration != nil) ? [configuration wraps] : YES;
  [_backend findString:string
             backwards:backwards
         caseSensitive:caseSensitive
                 wraps:wraps
            completion:^(BOOL matchFound) {
    if (completionHandler != NULL) {
      WKFindResult *r = [[[WKFindResult alloc] _initWithMatchFound:matchFound] autorelease];
      completionHandler(r);
    }
  }];
}


/* ----------------------------------------------------------- UA */

- (void)setCustomUserAgent:(NSString *)ua
{
  if (ua == _customUserAgent) return;
  [_customUserAgent release];
  _customUserAgent = [ua copy];
  [_backend setCustomUserAgent:ua];
}

- (void)setPageZoom:(CGFloat)zoom
{
  [_backend setPageZoom:zoom];
}

- (CGFloat)pageZoom
{
  return [_backend pageZoom];
}


/* ----------------------------------------- Backend host callbacks */

- (void)backendFrameDidChange:(GSWebKitBackend *)backend
{
  (void)backend;
  [self setNeedsDisplay:YES];
  if (_isSettling || [_pendingSnapshots count] > 0) {
    _lastPaint = GSWKNow();
    if (_firstPaint == 0) _firstPaint = _lastPaint;
    _GSWKPendingSnapshot *p;
    NSEnumerator *e = [_pendingSnapshots objectEnumerator];
    while ((p = [e nextObject]) != nil) {
      if (p->firstPaint == 0) p->firstPaint = _lastPaint;
    }
  }
}

- (BOOL)backendWantsNavigationPolicy:(GSWebKitBackend *)backend
{
  (void)backend;
  return [_navigationDelegate respondsToSelector:
             @selector(webView:decidePolicyForNavigationAction:decisionHandler:)];
}

- (void)backend:(GSWebKitBackend *)backend
    decidePolicyForNavigationToURL:(NSURL *)url
                    navigationType:(NSInteger)type
                       isNewWindow:(BOOL)isNewWindow
                          decision:(void (^)(NSInteger policy))decide
{
  (void)backend;
  if (![self backendWantsNavigationPolicy:backend]) {
    decide(WKNavigationActionPolicyAllow);
    return;
  }
  NSURLRequest *request = [NSURLRequest requestWithURL:url];
  WKSecurityOrigin *origin =
      [[[WKSecurityOrigin alloc] _initWithProtocol:[_currentURL scheme] ?: @""
                                              host:[_currentURL host] ?: @""
                                              port:[[_currentURL port] integerValue]]
          autorelease];
  NSURLRequest *current = (_currentURL != nil)
      ? [NSURLRequest requestWithURL:_currentURL] : nil;
  WKFrameInfo *source =
      [[[WKFrameInfo alloc] _initWithMainFrame:YES
                                       request:current
                                securityOrigin:origin
                                       webView:self] autorelease];
  /* A request for a new window has no target frame, as on Apple.
   * Otherwise the target is reported as the main frame: WPE's
   * decide-policy does not say which frame is navigating. */
  WKFrameInfo *target = isNewWindow ? nil
      : [[[WKFrameInfo alloc] _initWithMainFrame:YES
                                         request:request
                                  securityOrigin:origin
                                         webView:self] autorelease];
  WKNavigationAction *action =
      [[[WKNavigationAction alloc] _initWithRequest:request
                                     navigationType:(WKNavigationType)type
                                        sourceFrame:source
                                        targetFrame:target] autorelease];
  [_navigationDelegate webView:self
      decidePolicyForNavigationAction:action
                      decisionHandler:^(WKNavigationActionPolicy policy) {
    decide(policy);
  }];
}

- (BOOL)backendWantsResponsePolicy:(GSWebKitBackend *)backend
{
  (void)backend;
  return [_navigationDelegate respondsToSelector:
             @selector(webView:decidePolicyForNavigationResponse:decisionHandler:)];
}

- (void)backend:(GSWebKitBackend *)backend
    decidePolicyForResponse:(NSURLResponse *)response
                  mainFrame:(BOOL)mainFrame
            canShowMIMEType:(BOOL)canShow
                   decision:(void (^)(NSInteger policy))decide
{
  (void)backend;
  WKNavigationResponse *nr =
      [[[WKNavigationResponse alloc] _initWithResponse:response
                                          forMainFrame:mainFrame
                                       canShowMIMEType:canShow] autorelease];
  [_navigationDelegate webView:self
      decidePolicyForNavigationResponse:nr
                        decisionHandler:^(WKNavigationResponsePolicy policy) {
    if (policy == WKNavigationResponsePolicyDownload) {
      /* WebKit reports this response's download later, sometimes after
       * the load has failed: keep the response until then. */
      if (_downloadResponses == nil) {
        _downloadResponses = [[NSMutableArray alloc] init];
      }
      [_downloadResponses addObject:nr];
    }
    decide(policy);
  }];
}

- (void)backend:(GSWebKitBackend *)backend didStartDownload:(WKDownload *)download
{
  (void)backend;
  /* The oldest waiting response for this URL is this download's.  A
   * download that matches none (a link's download attribute, or
   * -startDownloadUsingRequest:) came from an action. */
  NSString *downloadURL = [[[download originalRequest] URL] absoluteString];
  WKNavigationResponse *response = nil;
  NSUInteger i, n = [_downloadResponses count];
  for (i = 0; i < n; i++) {
    WKNavigationResponse *r = [_downloadResponses objectAtIndex:i];
    if ([[[[r response] URL] absoluteString] isEqualToString:downloadURL]) {
      response = [[r retain] autorelease];
      [_downloadResponses removeObjectAtIndex:i];
      break;
    }
  }
  if (response != nil) {
    if ([_navigationDelegate respondsToSelector:
            @selector(webView:navigationResponse:didBecomeDownload:)]) {
      [_navigationDelegate webView:self
                navigationResponse:response
                 didBecomeDownload:download];
    }
    return;
  }
  if ([_navigationDelegate respondsToSelector:
          @selector(webView:navigationAction:didBecomeDownload:)]) {
    WKNavigationAction *action =
        [[[WKNavigationAction alloc] _initWithRequest:[download originalRequest]
                                       navigationType:WKNavigationTypeOther
                                          sourceFrame:nil
                                          targetFrame:nil] autorelease];
    [action _setShouldPerformDownload:YES];
    [_navigationDelegate webView:self
                navigationAction:action
               didBecomeDownload:download];
  }
}

- (NSURL *)_runSavePanelForFilename:(NSString *)name
{
  NSSavePanel *panel = [NSSavePanel savePanel];
  /* The server suggests the name: use no directories from it. */
  name = [name lastPathComponent];
  if ([name length] == 0 || [name isEqualToString:@"/"]
      || [name isEqualToString:@"."] || [name isEqualToString:@".."]) {
    name = @"download";
  }
  /* Not -runModal: in GNUstep it clears the name field. */
  return ([panel runModalForDirectory:[panel directory] file:name] == NSOKButton)
      ? [panel URL] : nil;
}

- (void)backendDidStartProvisionalNavigation:(GSWebKitBackend *)backend
{
  (void)backend;
  /* A response from an earlier navigation that never became a download
   * won't: don't let a later download of its URL claim it. */
  [_downloadResponses removeAllObjects];
  if ([_navigationDelegate respondsToSelector:
          @selector(webView:didStartProvisionalNavigation:)]) {
    [_navigationDelegate webView:self
        didStartProvisionalNavigation:_currentNavigation];
  }
}

- (void)backendDidCommitNavigation:(GSWebKitBackend *)backend
{
  (void)backend;
  /* Append committed URL to back-forward list. */
  NSURL *url = [_backend currentURL];
  if (url != nil) {
    WKBackForwardListItem *item =
        [[[WKBackForwardListItem alloc] _initWithURL:url
                                          initialURL:url
                                               title:_currentTitle] autorelease];
    [_backForwardList _appendItem:item];
  }
  if ([_navigationDelegate respondsToSelector:
          @selector(webView:didCommitNavigation:)]) {
    [_navigationDelegate webView:self didCommitNavigation:_currentNavigation];
  }
}

- (void)backendDidFinishNavigation:(GSWebKitBackend *)backend
{
  (void)backend;
  if ([_navigationDelegate respondsToSelector:
          @selector(webView:didFinishNavigation:)]) {
    [_navigationDelegate webView:self didFinishNavigation:_currentNavigation];
  }
}

- (void)backend:(GSWebKitBackend *)backend
    didFailNavigationWithError:(NSError *)error
                   provisional:(BOOL)provisional
{
  (void)backend;
  if (provisional) {
    if ([_navigationDelegate respondsToSelector:
            @selector(webView:didFailProvisionalNavigation:withError:)]) {
      [_navigationDelegate webView:self
            didFailProvisionalNavigation:_currentNavigation
                                withError:error];
    }
  } else {
    if ([_navigationDelegate respondsToSelector:
            @selector(webView:didFailNavigation:withError:)]) {
      [_navigationDelegate webView:self
                  didFailNavigation:_currentNavigation
                          withError:error];
    }
  }
}

- (void)backend:(GSWebKitBackend *)backend didChangeTitle:(NSString *)title
{
  (void)backend;
  if (title == _currentTitle) return;
  [self willChangeValueForKey:@"title"];
  [_currentTitle release];
  _currentTitle = [title copy];
  [self didChangeValueForKey:@"title"];
}

- (void)backend:(GSWebKitBackend *)backend didChangeURL:(NSURL *)url
{
  (void)backend;
  if ([url isEqual:_currentURL]) return;
  [self willChangeValueForKey:@"URL"];
  [_currentURL release];
  _currentURL = [url copy];
  [self didChangeValueForKey:@"URL"];
}

- (void)backend:(GSWebKitBackend *)backend
    didChangeEstimatedProgress:(double)progress
{
  (void)backend;
  if (progress == _estimatedProgress) return;
  [self willChangeValueForKey:@"estimatedProgress"];
  _estimatedProgress = progress;
  [self didChangeValueForKey:@"estimatedProgress"];
}

- (void)backend:(GSWebKitBackend *)backend didChangeIsLoading:(BOOL)isLoading
{
  (void)backend;
  if (isLoading == _isLoading) return;
  [self willChangeValueForKey:@"loading"];
  _isLoading = isLoading;
  [self didChangeValueForKey:@"loading"];
}

- (void)backendDidChangeBackForwardList:(GSWebKitBackend *)backend
{
  (void)backend;
}

- (void)backend:(GSWebKitBackend *)backend
        didChangeMouseTargetInfo:(NSDictionary *)info
{
  (void)backend;
  if (info == _mouseTargetInfo) return;
  [_mouseTargetInfo release];
  _mouseTargetInfo = [info copy];
}

- (void)backend:(GSWebKitBackend *)backend didChangeMouseCursor:(NSString *)token
{
  (void)backend;
  NSCursor *c;
  if ([token isEqualToString:@"pointer"]) {
    c = [NSCursor pointingHandCursor];
  } else if ([token isEqualToString:@"text"]) {
    c = [NSCursor IBeamCursor];
  } else {
    c = [NSCursor arrowCursor];
  }
  [_engineCursor release];
  _engineCursor = [c retain];
  [c set];
  /* Force AppKit to refresh its idea of the cursor rect for the next
   * mouse-move. */
  [[self window] invalidateCursorRectsForView:self];
}

/* Accessibility -----------------------------------------------------
 *
 * GNUstep's NSAccessibility surface is minimal in 0.32 — no NSView
 * role/attribute methods, no NSAccessibility protocol, no
 * NSAccessibilityWebAreaRole constant.  A meaningful implementation
 * would have to:
 *
 *   1. Bridge WebKit's accessibility tree (AT-SPI internally) into
 *      NSAccessibility, including incremental notifications for
 *      focus / value / structure changes.
 *   2. Surface heading / landmark / link roles from the page's
 *      ARIA so screen readers can navigate.
 *
 * Both are substantial enough to be their own project.  The stub
 * below is a single AT-SPI-compatible hint: -[NSView accessibilityRole]
 * (when GNUstep adds it) should report a web-content role so
 * assistive tech doesn't treat us as a generic group.  Until then
 * this is just a documentation anchor for a future contributor.
 */
- (NSString *)accessibilityRoleDescription
{
  return @"web content";
}

- (void)resetCursorRects
{
  if (_engineCursor != nil) {
    [self addCursorRect:[self visibleRect] cursor:_engineCursor];
  }
}

- (void)cursorUpdate:(NSEvent *)event
{
  (void)event;
  if (_engineCursor != nil) {
    [_engineCursor set];
  }
}

- (void)backend:(GSWebKitBackend *)backend
        didReceiveScriptMessageWithName:(NSString *)name
                                   body:(id)body
{
  (void)backend;
  WKUserContentController *ucc = [_configuration userContentController];
  if (ucc == nil) return;
  NSEnumerator *e = [[ucc _handlers] objectEnumerator];
  _GSWKScriptHandlerRegistration *reg;
  while ((reg = [e nextObject]) != nil) {
    if (![reg->_name isEqualToString:name]) {
      continue;
    }
    id <WKScriptMessageHandler> handler = reg->_handler;
    if (![handler respondsToSelector:
            @selector(userContentController:didReceiveScriptMessage:)]) {
      break;
    }
    WKContentWorld *world = reg->_world ?: [WKContentWorld pageWorld];
    NSString *scheme = [_currentURL scheme] ?: @"";
    NSString *host   = [_currentURL host]   ?: @"";
    WKSecurityOrigin *origin =
        [[[WKSecurityOrigin alloc] _initWithProtocol:scheme
                                                host:host
                                                port:0] autorelease];
    WKFrameInfo *frame =
        [[[WKFrameInfo alloc] _initWithMainFrame:YES
                                           request:nil
                                    securityOrigin:origin
                                           webView:self] autorelease];
    WKScriptMessage *msg =
        [[[WKScriptMessage alloc] _initWithName:name
                                            body:body
                                         webView:self
                                       frameInfo:frame
                                           world:world] autorelease];
    [handler userContentController:ucc didReceiveScriptMessage:msg];
    break;
  }
}


/* UI delegate alert/confirm/prompt fallback windows.  If the embedder
 * provides a UIDelegate that implements the runJavaScript* methods we
 * forward to it; otherwise we drive synchronous NSAlert/NSAlert prompt
 * panels. */

- (void)backend:(GSWebKitBackend *)backend
    runJavaScriptAlertWithMessage:(NSString *)message
                       completion:(void (^)(void))completion
{
  (void)backend;
  if ([_UIDelegate respondsToSelector:
          @selector(webView:runJavaScriptAlertPanelWithMessage:initiatedByFrame:completionHandler:)]) {
    [_UIDelegate webView:self
        runJavaScriptAlertPanelWithMessage:message
                          initiatedByFrame:[self _mainFrameInfo]
                         completionHandler:completion];
    return;
  }
  NSAlert *alert = [[[NSAlert alloc] init] autorelease];
  [alert setMessageText:@"JavaScript"];
  [alert setInformativeText:message ?: @""];
  [alert addButtonWithTitle:@"OK"];
  [alert runModal];
  if (completion) completion();
}

- (void)backend:(GSWebKitBackend *)backend
    runJavaScriptConfirmWithMessage:(NSString *)message
                         completion:(void (^)(BOOL))completion
{
  (void)backend;
  if ([_UIDelegate respondsToSelector:
          @selector(webView:runJavaScriptConfirmPanelWithMessage:initiatedByFrame:completionHandler:)]) {
    [_UIDelegate webView:self
        runJavaScriptConfirmPanelWithMessage:message
                            initiatedByFrame:[self _mainFrameInfo]
                           completionHandler:completion];
    return;
  }
  NSAlert *alert = [[[NSAlert alloc] init] autorelease];
  [alert setMessageText:@"JavaScript"];
  [alert setInformativeText:message ?: @""];
  [alert addButtonWithTitle:@"OK"];
  [alert addButtonWithTitle:@"Cancel"];
  NSModalResponse r = [alert runModal];
  if (completion) completion(r == NSAlertFirstButtonReturn);
}

- (void)backend:(GSWebKitBackend *)backend
    runJavaScriptPromptWithMessage:(NSString *)message
                        defaultText:(NSString *)defaultText
                         completion:(void (^)(NSString *))completion
{
  (void)backend;
  if ([_UIDelegate respondsToSelector:
          @selector(webView:runJavaScriptTextInputPanelWithPrompt:defaultText:initiatedByFrame:completionHandler:)]) {
    [_UIDelegate webView:self
        runJavaScriptTextInputPanelWithPrompt:message
                                  defaultText:defaultText
                             initiatedByFrame:[self _mainFrameInfo]
                            completionHandler:completion];
    return;
  }
  /* GNUstep's NSAlert has no accessory view, so the prompt is a panel
   * of its own: the message, a field and OK/Cancel. */
  NSString *answer = GSWKRunPromptPanel(message, defaultText);
  if (completion) completion(answer);
}

- (void)backend:(GSWebKitBackend *)backend
    runFileChooserAllowingMultiple:(BOOL)allowMultiple
                          mimeTypes:(NSArray *)mimeTypes
                         completion:(void (^)(NSArray *fileURLs))completion
{
  (void)backend; (void)mimeTypes;
  NSOpenPanel *panel = [NSOpenPanel openPanel];
  [panel setCanChooseFiles:YES];
  [panel setCanChooseDirectories:NO];
  [panel setAllowsMultipleSelection:allowMultiple];
  /* WPE gives us a list of mime types like "image/png"; mapping mime
   * types to NSOpenPanel.allowedFileTypes (which wants file
   * extensions) is non-trivial.  v1 leaves the filter unset, which
   * matches Safari's behaviour for unknown content-types. */
  NSInteger result = [panel runModal];
  if (result == NSOKButton) {
    completion([panel URLs]);
  } else {
    completion(nil);
  }
}

- (WKFrameInfo *)_mainFrameInfo
{
  NSString *scheme = [_currentURL scheme] ?: @"";
  NSString *host   = [_currentURL host]   ?: @"";
  WKSecurityOrigin *origin =
      [[[WKSecurityOrigin alloc] _initWithProtocol:scheme
                                              host:host
                                              port:0] autorelease];
  return [[[WKFrameInfo alloc] _initWithMainFrame:YES
                                           request:nil
                                    securityOrigin:origin
                                           webView:self] autorelease];
}

@end
