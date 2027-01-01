/* GSWebKitInternal.h
 *
 * Private declarations shared between the WK* facade classes and the
 * engine backend.  Not installed.
 *
 * Copyright (C) 2026 Free Software Foundation, Inc.
 *
 * This library is free software; you can redistribute it and/or modify
 * it under the terms of the GNU Lesser General Public License as
 * published by the Free Software Foundation; either version 2 of the
 * License, or (at your option) any later version.
 */

#ifndef GS_WEBKIT_INTERNAL_H
#define GS_WEBKIT_INTERNAL_H

#import <Foundation/Foundation.h>

#import <WebKit/WKBackForwardList.h>
#import <WebKit/WKBackForwardListItem.h>
#import <WebKit/WKContentWorld.h>
#import <WebKit/WKFrameInfo.h>
#import <WebKit/WKNavigation.h>
#import <WebKit/WKNavigationAction.h>
#import <WebKit/WKNavigationResponse.h>
#import <WebKit/WKScriptMessage.h>
#import <WebKit/WKScriptMessageHandler.h>
#import <WebKit/WKSecurityOrigin.h>
#import <WebKit/WKUserContentController.h>
#import <WebKit/WKWebsiteDataStore.h>

@interface WKBackForwardListItem ()
- (instancetype)_initWithURL:(NSURL *)url
                  initialURL:(NSURL *)initialURL
                       title:(NSString *)title;
@end

@interface WKBackForwardList ()
- (void)_appendItem:(WKBackForwardListItem *)item;
- (void)_setCurrentIndex:(NSInteger)index;
- (NSInteger)_currentIndex;
@end

@interface WKSecurityOrigin ()
- (instancetype)_initWithProtocol:(NSString *)protocol
                             host:(NSString *)host
                             port:(NSInteger)port;
@end

/* Ivars behind a public "weak" property.  configure picks one mode for
 * the library and its tests (GSWK_ZEROING_WEAK):
 *   1  __weak ivars (-fobjc-weak, libobjc2): nil once the object goes;
 *   0  non-retaining ivars; WKScriptMessage and WKFrameInfo reach their
 *      view through a reference the view clears as it goes. */
#ifndef GSWK_ZEROING_WEAK
#  error "GSWK_ZEROING_WEAK is not set: run ./configure"
#endif
#if GSWK_ZEROING_WEAK
#  if !defined(__has_feature) || !__has_feature(objc_arc_weak)
#    error "GSWK_ZEROING_WEAK=1 needs -fobjc-weak (see configure)"
#  endif
#  define GSWK_WEAK __weak
#else
#  define GSWK_WEAK
#endif

@class WKWebView;

#if !GSWK_ZEROING_WEAK
/* Fallback mode: a non-owning reference to a web view, shared by the
 * objects that hand it to the app (WKScriptMessage, WKFrameInfo).  The
 * view clears it as it goes, so they then report nil rather than a freed
 * view. */
@interface _GSWKWebViewRef : NSObject
{
@public
  WKWebView *view;   /* not retained */
}
+ (_GSWKWebViewRef *)refForWebView:(WKWebView *)webView;
@end
#endif

@interface WKFrameInfo ()
- (instancetype)_initWithMainFrame:(BOOL)mainFrame
                           request:(NSURLRequest *)request
                    securityOrigin:(WKSecurityOrigin *)origin
                           webView:(WKWebView *)webView;
@end

@interface WKNavigation ()
- (instancetype)_initWithRequest:(NSURLRequest *)request
                      identifier:(uint64_t)identifier;
- (uint64_t)_identifier;
- (void)_setRequest:(NSURLRequest *)request;
@end

@interface WKNavigationAction ()
- (instancetype)_initWithRequest:(NSURLRequest *)request
                  navigationType:(WKNavigationType)navigationType
                     sourceFrame:(WKFrameInfo *)source
                     targetFrame:(WKFrameInfo *)target;
- (void)_setShouldPerformDownload:(BOOL)flag;
@end

#import <WebKit/WKDownload.h>

/* The engine's side of a WKDownload. */
@protocol GSWebKitEngineDownload <NSObject>
/* Cancels; completion runs once the download has stopped. */
- (void)cancelWithCompletion:(void (^)(void))completion;
@end

/* The engine tells a WKDownload what happened; the WKDownload tells its
 * delegate. */
@interface WKDownload ()
- (instancetype)_initWithEngineHandle:(id <GSWebKitEngineDownload>)handle
                              request:(NSURLRequest *)request
                              webView:(WKWebView *)webView;
- (void)_decideDestinationUsingResponse:(NSURLResponse *)response
                      suggestedFilename:(NSString *)name
                             completion:(void (^)(NSURL *destination, BOOL overwrite))completion;
- (void)_setProgressCompletedUnitCount:(int64_t)bytes total:(int64_t)total;
- (void)_didFinish;
- (void)_didFailWithError:(NSError *)error;
- (BOOL)_engineHandleActive;
/* Nothing more will be heard from the engine. */
- (void)_detach;
@end

@interface WKNavigationResponse ()
- (instancetype)_initWithResponse:(NSURLResponse *)response
                     forMainFrame:(BOOL)forMainFrame
                  canShowMIMEType:(BOOL)canShow;
@end

@interface WKScriptMessage ()
- (instancetype)_initWithName:(NSString *)name
                         body:(id)body
                      webView:(WKWebView *)webView
                    frameInfo:(WKFrameInfo *)frame
                        world:(WKContentWorld *)world;
@end

@interface WKWebsiteDataStore ()
- (instancetype)_initPersistent:(BOOL)persistent;
/* The WebKitNetworkSession behind this store (unowned): the default
 * session for a persistent store, and this store's own ephemeral
 * session (webkit_network_session_new_ephemeral, created on first use)
 * for a non-persistent one. */
- (void *)_networkSession;
+ (unsigned)_wpeDataTypesFromSet:(NSSet<NSString *> *)dataTypes;
+ (long long)_wpeTimeSpanFromDate:(NSDate *)date;
@end

#import <WebKit/WKWebViewConfiguration.h>
@interface WKWebViewConfiguration ()
- (NSDictionary *)_schemeHandlers;
@end

extern void _GSWKStartSchemeTask(void *req, id handler, id webView);

/* Start the shared GLib pump (GSWebKitWPE.m) if it isn't running.  Call
 * before anything that waits on GLib's default main context: a web
 * view, a WKContentRuleListStore or WKHTTPCookieStore operation.  Safe
 * from any thread and idempotent. */
extern void GSWebKitEnsureGLibPump(void);
extern BOOL GSWebKitGLibPumpIsRunning(void);

/* Has every WKWebView tell its page about changes to whether it is on
 * screen, in a window, and focused.  Cheap when nothing changed; the
 * pump calls it each time round. */
extern void GSWKUpdateAllViewActivity(void);

@class WKHTTPCookieStore;
@interface WKHTTPCookieStore (Internal)
- (instancetype)_initWithCookieManager:(void *)manager;
@end

@interface WKUserContentController ()
- (NSArray *)_handlers;
- (NSArray *)_ruleLists;
- (void)_addWebView:(WKWebView *)webView;
- (void)_removeWebView:(WKWebView *)webView;
@end

#import <WebKit/WKWebView.h>
@interface WKWebView (GSWebKitInternal)
- (void)_userContentRuleListsDidChange:(WKUserContentController *)controller;
/* Asks the user where to save a download; nil if they cancel. */
- (NSURL *)_runSavePanelForFilename:(NSString *)name;
@end

@class WKContentRuleList;
@interface WKContentRuleList (Internal)
- (void *)_filter;
@end

#import <WebKit/WKFindConfiguration.h>
@interface WKFindResult ()
- (instancetype)_initWithMatchFound:(BOOL)found;
@end

/* Internal record describing one registered message handler.  Stored
 * in WKUserContentController's _handlers array and walked by
 * WKWebView to dispatch incoming bridge messages.  Visible to other
 * files in the framework so WKWebView can access the fields directly
 * without relying on KVC string lookups. */
@class WKContentWorld;
@protocol WKScriptMessageHandler;

@interface _GSWKScriptHandlerRegistration : NSObject
{
@public
  NSString *_name;
  id <WKScriptMessageHandler> _handler;   /* weak by Apple convention */
  WKContentWorld *_world;
}
- (instancetype)initWithHandler:(id <WKScriptMessageHandler>)h
                           name:(NSString *)n
                          world:(WKContentWorld *)w;
@end

#endif /* GS_WEBKIT_INTERNAL_H */
