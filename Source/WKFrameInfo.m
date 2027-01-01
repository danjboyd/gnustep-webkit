/* WKFrameInfo.m
 *
 * Copyright (C) 2026 Free Software Foundation, Inc.
 *
 * This library is free software; you can redistribute it and/or modify
 * it under the terms of the GNU Lesser General Public License as
 * published by the Free Software Foundation; either version 2 of the
 * License, or (at your option) any later version.
 */

#import <WebKit/WKFrameInfo.h>
#import <WebKit/WKWebView.h>
#import "GSWebKitInternal.h"

@implementation WKFrameInfo
{
  BOOL _isMainFrame;
  NSURLRequest *_request;
  WKSecurityOrigin *_securityOrigin;
#if GSWK_ZEROING_WEAK
  __weak WKWebView *_webView;
#else
  _GSWKWebViewRef *_webViewRef;   /* nil once the view has gone */
#endif
}

@synthesize mainFrame = _isMainFrame;
@synthesize request = _request;
@synthesize securityOrigin = _securityOrigin;
#if GSWK_ZEROING_WEAK
@synthesize webView = _webView;
#endif

- (instancetype)_initWithMainFrame:(BOOL)mainFrame
                           request:(NSURLRequest *)request
                    securityOrigin:(WKSecurityOrigin *)origin
                           webView:(WKWebView *)webView
{
  self = [super init];
  if (self != nil) {
    _isMainFrame    = mainFrame;
    _request        = [request copy];
    _securityOrigin = [origin retain];
#if GSWK_ZEROING_WEAK
    _webView        = webView;
#else
    _webViewRef     = [[_GSWKWebViewRef refForWebView:webView] retain];
#endif
  }
  return self;
}

- (id)copyWithZone:(NSZone *)zone
{
  WKFrameInfo *c = [[[self class] allocWithZone:zone] _initWithMainFrame:_isMainFrame
                                                                  request:_request
                                                           securityOrigin:_securityOrigin
                                                                  webView:[self webView]];
  return c;
}

- (void)dealloc
{
  [_request release];
  [_securityOrigin release];
#if !GSWK_ZEROING_WEAK
  [_webViewRef release];
#endif
  [super dealloc];
}

#if !GSWK_ZEROING_WEAK
- (WKWebView *)webView
{
  return (_webViewRef != nil) ? _webViewRef->view : nil;
}
#endif

@end
