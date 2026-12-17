/* GSWebKitBackend.h
 *
 * Internal abstraction over a web engine.  WKWebView owns a
 * GSWebKitBackend; the only concrete implementation today is the WPE
 * backend (GSWebKitWPE), but the interface is engine-agnostic so an
 * alternative engine (e.g. a future Servo or WebKitGTK fallback) can
 * slot in without touching the public WK* facade.
 *
 * Not installed.
 *
 * Copyright (C) 2026 Free Software Foundation, Inc.
 *
 * This library is free software; you can redistribute it and/or modify
 * it under the terms of the GNU Lesser General Public License as
 * published by the Free Software Foundation; either version 2 of the
 * License, or (at your option) any later version.
 */

#ifndef GS_WEBKIT_BACKEND_H
#define GS_WEBKIT_BACKEND_H

#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>

@class WKWebViewConfiguration;
@class WKWebView;
@class WKDownload;
@class GSWebKitBackend;

/* Callbacks that the backend posts up to its WKWebView host.  All
 * methods are delivered on the main thread.
 */
@protocol GSWebKitBackendHost <NSObject>

/* Pixel buffer for the view changed.  The new buffer can be retrieved
 * via -[GSWebKitBackend takeCurrentFrame].  Buffer is in 32-bit BGRA
 * (little-endian ARGB) format, which is what wl_shm/ARGB8888 yields.
 */
- (void)backendFrameDidChange:(GSWebKitBackend *)backend;

/* Navigation lifecycle. */
- (void)backendDidStartProvisionalNavigation:(GSWebKitBackend *)backend;
- (void)backendDidCommitNavigation:(GSWebKitBackend *)backend;
- (void)backendDidFinishNavigation:(GSWebKitBackend *)backend;
- (void)backend:(GSWebKitBackend *)backend
    didFailNavigationWithError:(NSError *)error
                   provisional:(BOOL)provisional;

/* Navigation policy.  The engine asks before it starts a navigation
 * (a link click, a form, back/forward, a reload, a load the host
 * started, or a request for a new window).  The host calls decide
 * exactly once, now or later: YES lets it go ahead, NO cancels it.
 * type is a WKNavigationType.  The backend asks only when
 * -backendWantsNavigationPolicy: says YES, so a host with no policy
 * delegate costs nothing. */
- (BOOL)backendWantsNavigationPolicy:(GSWebKitBackend *)backend;
- (void)backend:(GSWebKitBackend *)backend
    decidePolicyForNavigationToURL:(NSURL *)url
                    navigationType:(NSInteger)type
                       isNewWindow:(BOOL)isNewWindow
                          decision:(void (^)(NSInteger policy))decide;

/* Response policy: the same, for a response that has arrived. */
- (BOOL)backendWantsResponsePolicy:(GSWebKitBackend *)backend;
- (void)backend:(GSWebKitBackend *)backend
    decidePolicyForResponse:(NSURLResponse *)response
                  mainFrame:(BOOL)mainFrame
            canShowMIMEType:(BOOL)canShow
                   decision:(void (^)(NSInteger policy))decide;

/* Property changes. */
- (void)backend:(GSWebKitBackend *)backend didChangeTitle:(NSString *)title;
- (void)backend:(GSWebKitBackend *)backend didChangeURL:(NSURL *)url;
- (void)backend:(GSWebKitBackend *)backend didChangeEstimatedProgress:(double)p;
- (void)backend:(GSWebKitBackend *)backend didChangeIsLoading:(BOOL)isLoading;
- (void)backendDidChangeBackForwardList:(GSWebKitBackend *)backend;

/* Script bridge: a posted webkit.messageHandlers.NAME.postMessage(body). */
- (void)backend:(GSWebKitBackend *)backend
        didReceiveScriptMessageWithName:(NSString *)name
                                   body:(id)body;

/* The mouse is hovering over a new sort of content.  Sent as a string
 * token so the engine layer doesn't depend on AppKit's NSCursor.
 * Tokens: @"pointer" (over a link), @"text" (over editable text),
 * @"default" (anything else). */
- (void)backend:(GSWebKitBackend *)backend didChangeMouseCursor:(NSString *)token;

/* The mouse is now over a different kind of element.  info is keyed by
 * the GSWebKitMouseTarget* constants below.  Stale until the next call
 * (the host should cache it).  Empty dictionary means "nothing
 * interesting under the cursor". */
- (void)backend:(GSWebKitBackend *)backend
    didChangeMouseTargetInfo:(NSDictionary *)info;

/* UI delegate dialogs. */
- (void)backend:(GSWebKitBackend *)backend
    runJavaScriptAlertWithMessage:(NSString *)message
                       completion:(void (^)(void))completion;
- (void)backend:(GSWebKitBackend *)backend
    runJavaScriptConfirmWithMessage:(NSString *)message
                         completion:(void (^)(BOOL result))completion;
- (void)backend:(GSWebKitBackend *)backend
    runJavaScriptPromptWithMessage:(NSString *)message
                        defaultText:(NSString *)defaultText
                         completion:(void (^)(NSString *result))completion;

/* File chooser.  Engine asks for files; host (WKWebView) presents
 * NSOpenPanel and invokes the completion block with file URLs or nil
 * to cancel. */
- (void)backend:(GSWebKitBackend *)backend
    runFileChooserAllowingMultiple:(BOOL)allowMultiple
                          mimeTypes:(NSArray *)mimeTypes
                         completion:(void (^)(NSArray *fileURLs))completion;

/* A download has started.  The host offers it to the app, which may set
 * its delegate. */
- (void)backend:(GSWebKitBackend *)backend didStartDownload:(WKDownload *)download;

@end

/* Keys for the dictionary passed to -backend:didChangeMouseTargetInfo:.
 * BOOL keys are NSNumber-wrapped booleans, URL keys are NSString. */
extern NSString * const GSWebKitMouseTargetIsLink;       /* NSNumber bool */
extern NSString * const GSWebKitMouseTargetLinkURL;      /* NSString */
extern NSString * const GSWebKitMouseTargetIsImage;      /* NSNumber bool */
extern NSString * const GSWebKitMouseTargetImageURL;     /* NSString */
extern NSString * const GSWebKitMouseTargetIsMedia;      /* NSNumber bool */
extern NSString * const GSWebKitMouseTargetMediaURL;     /* NSString */
extern NSString * const GSWebKitMouseTargetIsEditable;   /* NSNumber bool */
extern NSString * const GSWebKitMouseTargetIsSelection;  /* NSNumber bool */


/* Mouse / pointer event mapping.  Mirrors wpe_input_pointer_event_type
 * but is exposed engine-neutrally.
 */
typedef NS_ENUM(NSInteger, GSWebKitPointerEventType) {
  GSWebKitPointerEventMove   = 1,
  GSWebKitPointerEventButton = 2
};


@interface GSWebKitBackend : NSObject

@property (nonatomic, assign) id <GSWebKitBackendHost> host;

/* Engine selection.  Returns nil if no engine is available at runtime. */
+ (GSWebKitBackend *)backendWithConfiguration:(WKWebViewConfiguration *)config;

/* Lifecycle. */
- (void)setSize:(NSSize)size scale:(CGFloat)scale;
- (void)shutdown;

/* Navigation. */
- (void)loadURL:(NSURL *)url;
- (void)loadHTMLString:(NSString *)html baseURL:(NSURL *)baseURL;
- (void)reload;
- (void)reloadFromOrigin;
- (void)stopLoading;
- (BOOL)canGoBack;
- (BOOL)canGoForward;
- (void)goBack;
- (void)goForward;

/* JS. */
- (void)evaluateJavaScript:(NSString *)javaScript
                completion:(void (^)(id result, NSError *error))completion;

/* Find in page. */
- (void)findString:(NSString *)text
        backwards:(BOOL)backwards
    caseSensitive:(BOOL)caseSensitive
            wraps:(BOOL)wraps
        completion:(void (^)(BOOL matchFound))completion;

/* Input method (composition).  Cursor is a UTF-16 offset into text. */
- (void)setMarkedText:(NSString *)text cursor:(NSUInteger)cursor;
- (void)commitText:(NSString *)text;
- (NSString *)markedText;
- (NSRect)caretRect;            /* view coordinates, top-left origin */

/* User content. */
- (void)addUserScript:(NSString *)source
        injectionTime:(NSInteger)injectionTime
     forMainFrameOnly:(BOOL)mainFrameOnly;
- (void)registerScriptMessageHandlerName:(NSString *)name;
- (void)unregisterScriptMessageHandlerName:(NSString *)name;
/* Replace the engine's content filters with these WKContentRuleLists
 * (WKUserContentController add/remove at run time).  Takes effect for
 * the next load. */
- (void)setContentRuleLists:(NSArray *)ruleLists;

/* NO paints nothing behind the page, so a page without its own
 * background shows what is behind the view. */
- (void)setDrawsBackground:(BOOL)drawsBackground;

/* Properties. */
- (NSString *)currentTitle;
- (NSURL *)currentURL;
- (double)currentEstimatedProgress;
- (BOOL)isLoading;
- (void)setCustomUserAgent:(NSString *)ua;
- (NSString *)customUserAgent;
- (void)setPageZoom:(CGFloat)zoom;
- (CGFloat)pageZoom;

/* Pixel buffer.  Returns the most recently exported frame as an
 * NSBitmapImageRep (RGBA bytes, premultiplied), or nil if no frame has
 * been delivered yet.  The returned rep is owned by the caller and may
 * outlive the backend's internal buffer rotation.
 */
- (NSBitmapImageRep *)takeCurrentFrame;
- (NSSize)currentFrameSize;

/* Input dispatch. */
- (void)dispatchPointerMoveAt:(NSPoint)point
                    modifiers:(uint32_t)modifiers
                    timestamp:(uint32_t)timestamp;
- (void)dispatchPointerButton:(int)button
                      pressed:(BOOL)pressed
                           at:(NSPoint)point
                    modifiers:(uint32_t)modifiers
                    timestamp:(uint32_t)timestamp;
- (void)dispatchScrollAt:(NSPoint)point
            deltaX:(double)dx
            deltaY:(double)dy
                modifiers:(uint32_t)modifiers
                timestamp:(uint32_t)timestamp;
/* What the page is told about its view.  Always all three together, so
 * that a change of one can't overwrite another: visible (on screen: the
 * page paints and document.hidden is false), in a window, and holding
 * the keyboard focus. */
- (void)setVisible:(BOOL)visible
          inWindow:(BOOL)inWindow
           focused:(BOOL)focused;

- (void)dispatchKeyCode:(uint32_t)keysym
              pressed:(BOOL)pressed
                modifiers:(uint32_t)modifiers
                timestamp:(uint32_t)timestamp;

@end

#endif /* GS_WEBKIT_BACKEND_H */
