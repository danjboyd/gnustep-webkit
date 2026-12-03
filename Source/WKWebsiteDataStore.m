/* WKWebsiteDataStore.m
 *
 * Copyright (C) 2026 Free Software Foundation, Inc.
 *
 * This library is free software; you can redistribute it and/or modify
 * it under the terms of the GNU Lesser General Public License as
 * published by the Free Software Foundation; either version 2 of the
 * License, or (at your option) any later version.
 */

#import <WebKit/WKWebsiteDataStore.h>
#import "GSWebKitInternal.h"

#include <wpe/webkit.h>

static WKWebsiteDataStore *gDefaultStore;
static NSLock *gDefaultStoreLock;

@implementation WKWebsiteDataStore
{
  BOOL _persistent;
  WKHTTPCookieStore *_httpCookieStore;
  WebKitNetworkSession *_ephemeralSession;   /* owned; non-persistent stores only */
}

@synthesize persistent = _persistent;

+ (void)initialize
{
  if (self != [WKWebsiteDataStore class]) {
    return;
  }
  gDefaultStoreLock = [[NSLock alloc] init];
}

+ (WKWebsiteDataStore *)defaultDataStore
{
  [gDefaultStoreLock lock];
  if (gDefaultStore == nil) {
    gDefaultStore = [[WKWebsiteDataStore alloc] _initPersistent:YES];
  }
  WKWebsiteDataStore *result = gDefaultStore;
  [gDefaultStoreLock unlock];
  return result;
}

+ (WKWebsiteDataStore *)nonPersistentDataStore
{
  return [[[WKWebsiteDataStore alloc] _initPersistent:NO] autorelease];
}

+ (NSSet *)allWebsiteDataTypes
{
  static NSSet *types = nil;
  if (types == nil) {
    types = [[NSSet alloc] initWithObjects:
             @"WKWebsiteDataTypeDiskCache",
             @"WKWebsiteDataTypeMemoryCache",
             @"WKWebsiteDataTypeOfflineWebApplicationCache",
             @"WKWebsiteDataTypeCookies",
             @"WKWebsiteDataTypeSessionStorage",
             @"WKWebsiteDataTypeLocalStorage",
             @"WKWebsiteDataTypeWebSQLDatabases",
             @"WKWebsiteDataTypeIndexedDBDatabases",
             nil];
  }
  return types;
}

- (instancetype)init
{
  return [self _initPersistent:YES];
}

- (WKHTTPCookieStore *)httpCookieStore
{
  if (_httpCookieStore == nil) {
    /* Lazy-initialise against this store's WebKitNetworkSession's
     * cookie manager.  For the default store that's the default
     * session, shared with any WKWebView using the default
     * configuration — same behaviour as Apple's defaultDataStore.  A
     * non-persistent store has its own ephemeral session. */
    WebKitNetworkSession *session = (WebKitNetworkSession *)[self _networkSession];
    WebKitCookieManager *cm = NULL;
    if (session != NULL) {
      cm = webkit_network_session_get_cookie_manager(session);
    }
    _httpCookieStore = [[WKHTTPCookieStore alloc] _initWithCookieManager:cm];
  }
  return _httpCookieStore;
}

- (void *)_networkSession
{
  if (_persistent) {
    return webkit_network_session_get_default();
  }
  if (_ephemeralSession == NULL) {
    /* Everything (cookies, caches, local storage) stays in memory and
     * goes when the last view using it and this store are released. */
    _ephemeralSession = webkit_network_session_new_ephemeral();
  }
  return _ephemeralSession;
}

- (void)dealloc
{
  [_httpCookieStore release];
  if (_ephemeralSession != NULL) {
    g_object_unref(_ephemeralSession);
    _ephemeralSession = NULL;
  }
  [super dealloc];
}

- (instancetype)_initPersistent:(BOOL)persistent
{
  self = [super init];
  if (self != nil) {
    _persistent = persistent;
  }
  return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder
{
  return [self _initPersistent:YES];
}

- (void)encodeWithCoder:(NSCoder *)coder
{
}

@end
