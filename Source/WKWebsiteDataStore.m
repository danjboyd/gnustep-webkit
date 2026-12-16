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

@interface _GSWKWebsiteDataClearContext : NSObject
{
@public
  void (^completionHandler)(void);
}
@end
@implementation _GSWKWebsiteDataClearContext @end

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

+ (unsigned)_wpeDataTypesFromSet:(NSSet<NSString *> *)dataTypes
{
  unsigned result = 0;
  if ([dataTypes containsObject:@"WKWebsiteDataTypeMemoryCache"]) {
    result |= WEBKIT_WEBSITE_DATA_MEMORY_CACHE;
  }
  if ([dataTypes containsObject:@"WKWebsiteDataTypeDiskCache"]) {
    result |= WEBKIT_WEBSITE_DATA_DISK_CACHE;
  }
  if ([dataTypes containsObject:@"WKWebsiteDataTypeOfflineWebApplicationCache"]) {
    result |= WEBKIT_WEBSITE_DATA_OFFLINE_APPLICATION_CACHE;
  }
  if ([dataTypes containsObject:@"WKWebsiteDataTypeSessionStorage"]) {
    result |= WEBKIT_WEBSITE_DATA_SESSION_STORAGE;
  }
  if ([dataTypes containsObject:@"WKWebsiteDataTypeLocalStorage"]) {
    result |= WEBKIT_WEBSITE_DATA_LOCAL_STORAGE;
  }
  if ([dataTypes containsObject:@"WKWebsiteDataTypeIndexedDBDatabases"]) {
    result |= WEBKIT_WEBSITE_DATA_INDEXEDDB_DATABASES;
  }
  if ([dataTypes containsObject:@"WKWebsiteDataTypeCookies"]) {
    result |= WEBKIT_WEBSITE_DATA_COOKIES;
  }
  return result;
}

+ (long long)_wpeTimeSpanFromDate:(NSDate *)date
{
  /* 0 tells WebKit "everything".  Callers ask for everything with
   * distantPast or the 1970 date; WPE can remove cookies only that way. */
  if (date == nil || [date timeIntervalSince1970] <= 0) {
    return 0;
  }
  NSTimeInterval age = -[date timeIntervalSinceNow];
  return (long long)(MAX(0.0, age) * G_TIME_SPAN_SECOND);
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

static void _gswk_clear_website_data_done(GObject *source,
                                         GAsyncResult *result,
                                         gpointer data)
{
  _GSWKWebsiteDataClearContext *context =
      (_GSWKWebsiteDataClearContext *)data;
  GError *error = NULL;
  webkit_website_data_manager_clear_finish(
      WEBKIT_WEBSITE_DATA_MANAGER(source), result, &error);
  if (error != NULL) {
    g_error_free(error);
  }
  if (context->completionHandler != NULL) {
    context->completionHandler();
    Block_release(context->completionHandler);
  }
  [context release];
}

- (void)removeDataOfTypes:(NSSet<NSString *> *)dataTypes
           modifiedSince:(NSDate *)date
       completionHandler:(void (^)(void))completionHandler
{
  WebKitWebsiteDataTypes types = (WebKitWebsiteDataTypes)
      [[self class] _wpeDataTypesFromSet:dataTypes];

  /* Nothing was modified after a date still to come: remove nothing.
   * (A timespan of 0 would tell WebKit to remove everything.) */
  if (types == 0 || (date != nil && [date timeIntervalSinceNow] > 0)) {
    if (completionHandler != NULL) {
      completionHandler();
    }
    return;
  }

  /* This store's own session: the default one, or its ephemeral one. */
  WebKitNetworkSession *session =
      (WebKitNetworkSession *)[self _networkSession];
  WebKitWebsiteDataManager *manager = session != NULL
      ? webkit_network_session_get_website_data_manager(session)
      : NULL;
  if (manager == NULL) {
    if (completionHandler != NULL) {
      completionHandler();
    }
    return;
  }

  _GSWKWebsiteDataClearContext *context =
      [[_GSWKWebsiteDataClearContext alloc] init];
  context->completionHandler = completionHandler != NULL
      ? Block_copy(completionHandler)
      : NULL;
  GTimeSpan timespan = (GTimeSpan)
      [[self class] _wpeTimeSpanFromDate:date];
  webkit_website_data_manager_clear(manager, types, timespan, NULL,
                                    _gswk_clear_website_data_done, context);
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
