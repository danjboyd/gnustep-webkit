/* WebKitErrors.h
 *
 * WebKit's own load errors (WebKitErrorDomain), as on macOS: a
 * navigation delegate's -didFailProvisionalNavigation:withError: gets
 * these when a policy decision stops a load.
 *
 * Copyright (C) 2026 Free Software Foundation, Inc.
 *
 * This library is free software; you can redistribute it and/or modify
 * it under the terms of the GNU Lesser General Public License as
 * published by the Free Software Foundation; either version 2 of the
 * License, or (at your option) any later version.
 */

#ifndef GNUstep_H_WebKitErrors
#define GNUstep_H_WebKitErrors

#import <WebKit/WKFoundation.h>

WK_EXTERN NSString * const WebKitErrorDomain;

enum {
  WebKitErrorCannotShowMIMEType = 100,
  WebKitErrorCannotShowURL = 101,
  /* A policy decision (a Cancel, or Download) stopped the frame's load. */
  WebKitErrorFrameLoadInterruptedByPolicyChange = 102,
  /* The URL's port is one WebKit refuses to load from. */
  WebKitErrorCannotUseRestrictedPort = 103,
};

#endif /* GNUstep_H_WebKitErrors */
