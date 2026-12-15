/* WKWebViewConfiguration.m
 *
 * Copyright (C) 2026 Free Software Foundation, Inc.
 *
 * This library is free software; you can redistribute it and/or modify
 * it under the terms of the GNU Lesser General Public License as
 * published by the Free Software Foundation; either version 2 of the
 * License, or (at your option) any later version.
 */

#import <WebKit/WKWebViewConfiguration.h>

@implementation WKWebViewConfiguration
{
  WKProcessPool *_processPool;
  WKPreferences *_preferences;
  WKUserContentController *_userContentController;
  WKWebsiteDataStore *_websiteDataStore;
  WKWebpagePreferences *_defaultWebpagePreferences;
  NSString *_applicationNameForUserAgent;
  BOOL _suppressesIncrementalRendering;
  BOOL _allowsAirPlayForMediaPlayback;
  BOOL _limitsNavigationsToAppBoundDomains;
  BOOL _upgradeKnownHostsToHTTPS;
  NSMutableDictionary *_schemeHandlers;  /* scheme(lowercase) -> handler */
}

@synthesize processPool = _processPool;
@synthesize preferences = _preferences;
@synthesize userContentController = _userContentController;
@synthesize websiteDataStore = _websiteDataStore;
@synthesize applicationNameForUserAgent = _applicationNameForUserAgent;
@synthesize suppressesIncrementalRendering = _suppressesIncrementalRendering;
@synthesize allowsAirPlayForMediaPlayback = _allowsAirPlayForMediaPlayback;
@synthesize limitsNavigationsToAppBoundDomains = _limitsNavigationsToAppBoundDomains;
@synthesize upgradeKnownHostsToHTTPS = _upgradeKnownHostsToHTTPS;

- (instancetype)init
{
  self = [super init];
  if (self != nil) {
    _processPool           = [[WKProcessPool alloc] init];
    _preferences           = [[WKPreferences alloc] init];
    _userContentController = [[WKUserContentController alloc] init];
    _websiteDataStore      = [[WKWebsiteDataStore defaultDataStore] retain];
    _defaultWebpagePreferences = [[WKWebpagePreferences alloc] init];
    _allowsAirPlayForMediaPlayback = YES;
  }
  return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder
{
  return [self init];
}

- (void)encodeWithCoder:(NSCoder *)coder
{
}

- (id)copyWithZone:(NSZone *)zone
{
  WKWebViewConfiguration *c = [[[self class] allocWithZone:zone] init];
  /* Replace defaults with our values where they were customised. */
  [c->_processPool release];
  c->_processPool = [_processPool retain];
  [c->_preferences release];
  c->_preferences = [_preferences retain];
  [c->_userContentController release];
  c->_userContentController = [_userContentController retain];
  [c->_websiteDataStore release];
  c->_websiteDataStore = [_websiteDataStore retain];
  [c->_defaultWebpagePreferences release];
  c->_defaultWebpagePreferences = [_defaultWebpagePreferences copy];
  c->_applicationNameForUserAgent = [_applicationNameForUserAgent copy];
  c->_suppressesIncrementalRendering = _suppressesIncrementalRendering;
  c->_allowsAirPlayForMediaPlayback  = _allowsAirPlayForMediaPlayback;
  c->_limitsNavigationsToAppBoundDomains = _limitsNavigationsToAppBoundDomains;
  c->_upgradeKnownHostsToHTTPS = _upgradeKnownHostsToHTTPS;
  if (_schemeHandlers != nil) {
    c->_schemeHandlers = [_schemeHandlers mutableCopy];
  }
  return c;
}

- (void)setProcessPool:(WKProcessPool *)pool
{
  if (pool == _processPool) return;
  [_processPool release];
  _processPool = [pool retain];
}

- (WKWebpagePreferences *)defaultWebpagePreferences
{
  return _defaultWebpagePreferences;
}

- (void)setDefaultWebpagePreferences:(WKWebpagePreferences *)prefs
{
  WKWebpagePreferences *c = (prefs != nil) ? [prefs copy] : [[WKWebpagePreferences alloc] init];
  [_defaultWebpagePreferences release];
  _defaultWebpagePreferences = c;
}

- (void)setPreferences:(WKPreferences *)prefs
{
  if (prefs == _preferences) return;
  [_preferences release];
  _preferences = [prefs retain];
}

- (void)setUserContentController:(WKUserContentController *)ucc
{
  if (ucc == _userContentController) return;
  [_userContentController release];
  _userContentController = [ucc retain];
}

- (void)setWebsiteDataStore:(WKWebsiteDataStore *)ds
{
  if (ds == _websiteDataStore) return;
  [_websiteDataStore release];
  _websiteDataStore = [ds retain];
}

- (void)setApplicationNameForUserAgent:(NSString *)name
{
  if (name == _applicationNameForUserAgent) return;
  [_applicationNameForUserAgent release];
  _applicationNameForUserAgent = [name copy];
}

- (void)setURLSchemeHandler:(id <WKURLSchemeHandler>)handler
               forURLScheme:(NSString *)scheme
{
  if ([scheme length] == 0) return;
  if (_schemeHandlers == nil) {
    _schemeHandlers = [[NSMutableDictionary alloc] init];
  }
  NSString *key = [scheme lowercaseString];
  if (handler == nil) {
    [_schemeHandlers removeObjectForKey:key];
  } else {
    [_schemeHandlers setObject:handler forKey:key];
  }
}

- (id <WKURLSchemeHandler>)urlSchemeHandlerForURLScheme:(NSString *)scheme
{
  if ([scheme length] == 0) return nil;
  return [_schemeHandlers objectForKey:[scheme lowercaseString]];
}

- (NSDictionary *)_schemeHandlers
{
  return _schemeHandlers;
}

- (void)dealloc
{
  [_processPool release];
  [_preferences release];
  [_userContentController release];
  [_websiteDataStore release];
  [_defaultWebpagePreferences release];
  [_applicationNameForUserAgent release];
  [_schemeHandlers release];
  [super dealloc];
}

@end
