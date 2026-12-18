/* WKWindowFeatures.h
 *
 * Copyright (C) 2026 Free Software Foundation, Inc.
 *
 * This library is free software; you can redistribute it and/or modify
 * it under the terms of the GNU Lesser General Public License as
 * published by the Free Software Foundation; either version 2 of the
 * License, or (at your option) any later version.
 */

#ifndef GNUstep_H_WKWindowFeatures
#define GNUstep_H_WKWindowFeatures

#import <WebKit/WKFoundation.h>

@class NSNumber;

NS_ASSUME_NONNULL_BEGIN

/* What a page asked for when opening a window.  Each property is nil
 * when the page didn't say.  Opening a link in a new window from the
 * context menu asks for nothing, so all of them are nil. */
@interface WKWindowFeatures : NSObject
@property (nullable, nonatomic, readonly) NSNumber *menuBarVisibility;
@property (nullable, nonatomic, readonly) NSNumber *statusBarVisibility;
@property (nullable, nonatomic, readonly) NSNumber *toolbarsVisibility;
@property (nullable, nonatomic, readonly) NSNumber *allowsResizing;
@property (nullable, nonatomic, readonly) NSNumber *x;
@property (nullable, nonatomic, readonly) NSNumber *y;
@property (nullable, nonatomic, readonly) NSNumber *width;
@property (nullable, nonatomic, readonly) NSNumber *height;
@end

NS_ASSUME_NONNULL_END

#endif /* GNUstep_H_WKWindowFeatures */
