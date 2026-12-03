/* WKWebpagePreferences.m
 *
 * Copyright (C) 2026 Free Software Foundation, Inc.
 *
 * This library is free software; you can redistribute it and/or modify
 * it under the terms of the GNU Lesser General Public License as
 * published by the Free Software Foundation; either version 2 of the
 * License, or (at your option) any later version.
 */

#import <WebKit/WKWebpagePreferences.h>

@implementation WKWebpagePreferences
{
  BOOL _allowsContentJavaScript;
}

@synthesize allowsContentJavaScript = _allowsContentJavaScript;

- (instancetype)init
{
  self = [super init];
  if (self != nil) {
    _allowsContentJavaScript = YES;
  }
  return self;
}

- (id)copyWithZone:(NSZone *)zone
{
  WKWebpagePreferences *c = [[[self class] allocWithZone:zone] init];
  c->_allowsContentJavaScript = _allowsContentJavaScript;
  return c;
}

@end
