/* WKWebpagePreferences.h
 *
 * Copyright (C) 2026 Free Software Foundation, Inc.
 *
 * This library is free software; you can redistribute it and/or modify
 * it under the terms of the GNU Lesser General Public License as
 * published by the Free Software Foundation; either version 2 of the
 * License, or (at your option) any later version.
 */

#ifndef GNUstep_H_WKWebpagePreferences
#define GNUstep_H_WKWebpagePreferences

#import <WebKit/WKFoundation.h>

NS_ASSUME_NONNULL_BEGIN

/* Per-page preferences (WKWebViewConfiguration.defaultWebpagePreferences).
 *
 * allowsContentJavaScript = NO stops the page's own JavaScript: <script>
 * elements, event-handler attributes and javascript: URLs are dropped
 * while the page is parsed (WPE's enable-javascript-markup).  JavaScript
 * the app runs itself (evaluateJavaScript:, WKUserScript, script message
 * handlers) still works, as on Apple.  WKPreferences.javaScriptEnabled = NO
 * turns off both. */
@interface WKWebpagePreferences : NSObject <NSCopying>

@property (nonatomic) BOOL allowsContentJavaScript;   /* default YES */

@end

NS_ASSUME_NONNULL_END

#endif /* GNUstep_H_WKWebpagePreferences */
