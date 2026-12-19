/* WKWindowFeatures.m
 *
 * Copyright (C) 2026 Free Software Foundation, Inc.
 */

#import <Foundation/Foundation.h>
#import <WebKit/WKWindowFeatures.h>

@implementation WKWindowFeatures {
  NSNumber *_menuBarVisibility, *_statusBarVisibility, *_toolbarsVisibility;
  NSNumber *_allowsResizing, *_x, *_y, *_width, *_height;
}
@synthesize menuBarVisibility = _menuBarVisibility;
@synthesize statusBarVisibility = _statusBarVisibility;
@synthesize toolbarsVisibility = _toolbarsVisibility;
@synthesize allowsResizing = _allowsResizing;
@synthesize x = _x;
@synthesize y = _y;
@synthesize width = _width;
@synthesize height = _height;

- (void)dealloc
{
  [_menuBarVisibility release];
  [_statusBarVisibility release];
  [_toolbarsVisibility release];
  [_allowsResizing release];
  [_x release];
  [_y release];
  [_width release];
  [_height release];
  [super dealloc];
}
@end
