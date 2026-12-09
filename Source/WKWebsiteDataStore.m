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
  if (date == nil) {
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
    /* Lazy-initialise against the default WebKitNetworkSession's
     * cookie manager.  Using the default session means cookies set or
     * read here are shared with any WKWebView using the default
     * configuration — same behaviour as Apple's defaultDataStore. */
    WebKitNetworkSession *session = webkit_network_session_get_default();
    WebKitCookieManager *cm = NULL;
    if (session != NULL) {
      cm = webkit_network_session_get_cookie_manager(session);
    }
    _httpCookieStore = [[WKHTTPCookieStore alloc] _initWithCookieManager:cm];
  }
  return _httpCookieStore;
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

  if (types == 0) {
    if (completionHandler != NULL) {
      completionHandler();
    }
    return;
  }

  WebKitNetworkSession *session = [self isPersistent]
      ? webkit_network_session_get_default()
      : NULL;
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
