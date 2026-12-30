/* WKDownload.m
 *
 * Copyright (C) 2026 Free Software Foundation, Inc.
 */

#import <WebKit/WKDownload.h>
#import <WebKit/WKDownloadDelegate.h>
#import "GSWebKitInternal.h"

@interface _GSWKDownloadDestination : NSObject
@end
@implementation _GSWKDownloadDestination
{
  WKDownload *_download;
  NSString *_filename;
  void (^_completion)(NSURL *, BOOL);
}
- (instancetype)initWithDownload:(WKDownload *)download
                       filename:(NSString *)filename
                     completion:(void (^)(NSURL *, BOOL))completion
{
  self = [super init];
  if (self != nil) {
    _download = [download retain];
    _filename = [filename copy];
    _completion = [completion copy];
  }
  return self;
}
- (void)present
{
  if (![_download _engineHandleActive] || [_download webView] == nil) {
    _completion(nil, NO);
    return;
  }
  _completion([[_download webView] _runSavePanelForFilename:_filename], YES);
}
- (void)dealloc
{
  [_completion release];
  [_filename release];
  [_download release];
  [super dealloc];
}
@end

@implementation WKDownload
{
  id <WKDownloadDelegate> _delegate;        /* not retained */
  NSURLRequest *_originalRequest;
  WKWebView    *_webView;                   /* not retained; cleared by -_detach */
  NSProgress   *_progress;
  id <GSWebKitEngineDownload> _engineHandle;   /* nil once the engine is done */
}

@synthesize delegate = _delegate;
@synthesize originalRequest = _originalRequest;
@synthesize webView = _webView;
@synthesize progress = _progress;

- (instancetype)_initWithEngineHandle:(id <GSWebKitEngineDownload>)handle
                              request:(NSURLRequest *)request
                              webView:(WKWebView *)webView
{
  self = [super init];
  if (self != nil) {
    _engineHandle = [handle retain];
    _originalRequest = [request copy];
    _webView = webView;
    _progress = [[NSProgress alloc] init];
    [_progress setTotalUnitCount:-1];
  }
  return self;
}

 
- (void)_setProgressCompletedUnitCount:(int64_t)bytes total:(int64_t)total
{
  [_progress setTotalUnitCount:total];
  [_progress setCompletedUnitCount:bytes];
}

- (void)_decideDestinationUsingResponse:(NSURLResponse *)response
                      suggestedFilename:(NSString *)name
                             completion:(void (^)(NSURL *, BOOL))completion
{
  if (_delegate == nil) {
    /* WebKit delivers this from a GLib callback. Opening the save panel here
       pumps AppKit's nested run loop while gnustep-webkit is still dispatching
       GLib sources; occasionally GLib then resumes with a source that has
       already been removed. Let the callback return before presenting it. */
    _GSWKDownloadDestination *destination =
        [[_GSWKDownloadDestination alloc] initWithDownload:self
                                                filename:name
                                              completion:completion];
    [destination performSelector:@selector(present) withObject:nil afterDelay:0];
    [destination release];
    return;
  }
  [_delegate download:self
      decideDestinationUsingResponse:response
                   suggestedFilename:name
                   completionHandler:^(NSURL *destination) {
    completion(destination, NO);
  }];
}

- (BOOL)_engineHandleActive
{
  return _engineHandle != nil;
}

- (void)_didFinish
{
  if ([_delegate respondsToSelector:@selector(downloadDidFinish:)]) {
    [_delegate downloadDidFinish:self];
  }
}

- (void)_didFailWithError:(NSError *)error
{
  if (_delegate == nil) {
    NSLog(@"WKWebView: download failed: %@", [error localizedDescription]);
  } else if ([_delegate respondsToSelector:
                 @selector(download:didFailWithError:resumeData:)]) {
    [_delegate download:self didFailWithError:error resumeData:nil];
  }
}

- (void)_detach
{
  _webView = nil;
  [_engineHandle autorelease];
  _engineHandle = nil;
}

- (void)cancel:(void (^)(NSData *resumeData))completionHandler
{
  if (_engineHandle == nil) {
    if (completionHandler != NULL) completionHandler(nil);
    return;
  }
  [_engineHandle cancelWithCompletion:^{
    if (completionHandler != NULL) completionHandler(nil);
  }];
}

- (void)dealloc
{
  [_engineHandle release];
  [_originalRequest release];
  [_progress release];
  [super dealloc];
}

@end
