/* WKDownload.m
 *
 * Copyright (C) 2026 Free Software Foundation, Inc.
 */

#import <WebKit/WKDownload.h>
#import <WebKit/WKDownloadDelegate.h>
#import "GSWebKitInternal.h"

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
    /* The panel has already asked about replacing an existing file. */
    completion([[[_webView retain] autorelease] _runSavePanelForFilename:name], YES);
    return;
  }
  [_delegate download:self
      decideDestinationUsingResponse:response
                   suggestedFilename:name
                   completionHandler:^(NSURL *destination) {
    completion(destination, NO);
  }];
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
