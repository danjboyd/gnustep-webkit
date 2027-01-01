/* wktests.m
 *
 * Unit tests for value-type classes in the WebKit framework.  No
 * NSApplication, no WKWebView (which requires an engine).  Just
 * exercise the API contracts.
 *
 * Copyright (C) 2026 Free Software Foundation, Inc.
 */

#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <WebKit/WebKit.h>
#include <stdio.h>
#include <unistd.h>
#include <objc/runtime.h>

@interface WKWebsiteDataStore (_Test)
+ (unsigned)_wpeDataTypesFromSet:(NSSet<NSString *> *)dataTypes;
+ (long long)_wpeTimeSpanFromDate:(NSDate *)date;
@end

/* Re-declare the small slice of internal API we need to drive the
 * value types from outside the framework's own implementation files. */
@interface WKBackForwardListItem (_Test)
- (instancetype)_initWithURL:(NSURL *)url
                  initialURL:(NSURL *)initialURL
                       title:(NSString *)title;
@end
@interface WKBackForwardList (_Test)
- (void)_appendItem:(WKBackForwardListItem *)item;
- (void)_setCurrentIndex:(NSInteger)index;
@end
@interface WKUserContentController (_Test)
- (NSArray *)_handlers;
- (NSArray *)_ruleLists;
- (void)_addWebView:(WKWebView *)webView;
- (void)_removeWebView:(WKWebView *)webView;
@end
@interface WKContentRuleList (_Test)
- (instancetype)_initWithIdentifier:(NSString *)ident filter:(void *)filter;
@end
/* WKWebView's side of the engine's navigation-policy question
 * (GSWebKitBackendHost). */
@interface WKWebView (_Test)
- (BOOL)backendWantsNavigationPolicy:(id)backend;
- (void)backend:(id)backend
    decidePolicyForNavigationToURL:(NSURL *)url
                    navigationType:(NSInteger)type
                       isNewWindow:(BOOL)isNewWindow
                          decision:(void (^)(NSInteger policy))decide;
@end

/* Stands in for a WKWebView using a WKUserContentController: counts
 * rule-list changes and keeps the last list it was given. */
@interface _TestRuleListView : NSObject
{
@public
  int changes;
  NSArray *last;
}
@end
@implementation _TestRuleListView
- (void)_userContentRuleListsDidChange:(WKUserContentController *)c
{
  changes++;
  [last release];
  last = [[c _ruleLists] copy];
}
- (void)dealloc { [last release]; [super dealloc]; }
@end

/* A navigation delegate that records what it was asked and answers
 * with a set policy. */
@interface _TestPolicyDelegate : NSObject <WKNavigationDelegate>
{
@public
  WKNavigationAction *asked;
  WKNavigationActionPolicy answer;
  int calls;
}
@end
@implementation _TestPolicyDelegate
- (void)webView:(WKWebView *)webView
    decidePolicyForNavigationAction:(WKNavigationAction *)action
                    decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler
{
  (void)webView;
  calls++;
  [asked release];
  asked = [action retain];
  decisionHandler(answer);
}
- (void)dealloc { [asked release]; [super dealloc]; }
@end
@interface _TestNoPolicyDelegate : NSObject <WKNavigationDelegate>
@end
@implementation _TestNoPolicyDelegate
@end
@interface WKSecurityOrigin (_Test)
- (instancetype)_initWithProtocol:(NSString *)protocol
                             host:(NSString *)host
                             port:(NSInteger)port;
@end
@interface WKFrameInfo (_Test)
- (instancetype)_initWithMainFrame:(BOOL)mainFrame
                           request:(NSURLRequest *)request
                    securityOrigin:(WKSecurityOrigin *)origin
                           webView:(WKWebView *)webView;
@end
@interface WKNavigation (_Test)
- (instancetype)_initWithRequest:(NSURLRequest *)request
                       identifier:(uint64_t)identifier;
- (uint64_t)_identifier;
@end
@interface WKNavigationAction (_Test)
- (instancetype)_initWithRequest:(NSURLRequest *)request
                  navigationType:(WKNavigationType)navigationType
                     sourceFrame:(WKFrameInfo *)source
                     targetFrame:(WKFrameInfo *)target;
@end
@interface WKNavigationResponse (_Test)
- (instancetype)_initWithResponse:(NSURLResponse *)response
                     forMainFrame:(BOOL)forMainFrame
                  canShowMIMEType:(BOOL)canShow;
@end
@interface WKWebsiteDataStore (_Test)
- (void *)_networkSession;
@end
/* The shared GLib pump (GSWebKitWPE.m). */
extern BOOL GSWebKitGLibPumpIsRunning(void);
/* WPE's own answer, not ours: is this session in memory only? */
extern int webkit_network_session_is_ephemeral(void *session);
@interface WKScriptMessage (_Test)
- (instancetype)_initWithName:(NSString *)name
                         body:(id)body
                      webView:(WKWebView *)webView
                    frameInfo:(WKFrameInfo *)frame
                        world:(WKContentWorld *)world;
@end

static int g_pass = 0;
static int g_fail = 0;

#define EXPECT(cond, msg) do { \
    if (cond) { g_pass++; fprintf(stderr, "  PASS %s\n", msg); } \
    else      { g_fail++; fprintf(stderr, "  FAIL %s\n", msg); } \
  } while (0)


static void test_WKWebViewConfiguration_defaults(void)
{
  fprintf(stderr, "[WKWebViewConfiguration defaults]\n");
  WKWebViewConfiguration *c = [[[WKWebViewConfiguration alloc] init] autorelease];
  EXPECT([c processPool] != nil, "processPool not nil");
  EXPECT([c preferences] != nil, "preferences not nil");
  EXPECT([c userContentController] != nil, "userContentController not nil");
  EXPECT([c websiteDataStore] != nil, "websiteDataStore not nil");
  EXPECT([[c preferences] javaScriptEnabled], "JS enabled by default");
}

static void test_WKWebViewConfiguration_copy(void)
{
  fprintf(stderr, "[WKWebViewConfiguration copy]\n");
  WKWebViewConfiguration *a = [[[WKWebViewConfiguration alloc] init] autorelease];
  [a setApplicationNameForUserAgent:@"TestApp/1"];
  [[a preferences] setJavaScriptCanOpenWindowsAutomatically:YES];
  WKWebViewConfiguration *b = [[a copy] autorelease];
  EXPECT([[b applicationNameForUserAgent] isEqualToString:@"TestApp/1"],
         "applicationNameForUserAgent carried");
  EXPECT([[b preferences] javaScriptCanOpenWindowsAutomatically],
         "preferences carried");
  /* Mutate b; a should be unchanged. */
  [b setApplicationNameForUserAgent:@"TestApp/2"];
  EXPECT([[a applicationNameForUserAgent] isEqualToString:@"TestApp/1"],
         "original unchanged after copy mutation");
}

static void test_WKBackForwardList_appends(void)
{
  fprintf(stderr, "[WKBackForwardList appends]\n");
  WKBackForwardList *list = [[[WKBackForwardList alloc] init] autorelease];
  EXPECT([list currentItem] == nil, "empty list has no current");
  EXPECT([[list backList] count] == 0, "empty back list");

  /* Use private API to append. */
  NSURL *u1 = [NSURL URLWithString:@"http://a.example/"];
  WKBackForwardListItem *i1 =
      [[[WKBackForwardListItem alloc] _initWithURL:u1
                                        initialURL:u1
                                             title:@"A"] autorelease];
  [list _appendItem:i1];
  EXPECT([[list currentItem] URL] != nil, "currentItem after 1 append");
  EXPECT([[[list currentItem] URL] isEqual:u1], "currentItem URL matches");

  NSURL *u2 = [NSURL URLWithString:@"http://b.example/"];
  WKBackForwardListItem *i2 =
      [[[WKBackForwardListItem alloc] _initWithURL:u2
                                        initialURL:u2
                                             title:@"B"] autorelease];
  [list _appendItem:i2];
  EXPECT([[[list currentItem] URL] isEqual:u2], "currentItem advances");
  EXPECT([[list backList] count] == 1, "one item in back list");
  EXPECT([[[list backItem] URL] isEqual:u1], "backItem is u1");
}

static void test_WKUserContentController_scripts(void)
{
  fprintf(stderr, "[WKUserContentController scripts]\n");
  WKUserContentController *ucc =
      [[[WKUserContentController alloc] init] autorelease];
  EXPECT([[ucc userScripts] count] == 0, "no scripts initially");

  WKUserScript *s =
      [[[WKUserScript alloc] initWithSource:@"console.log('hi')"
                              injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                           forMainFrameOnly:YES] autorelease];
  [ucc addUserScript:s];
  EXPECT([[ucc userScripts] count] == 1, "one script after add");
  EXPECT([[ucc userScripts] containsObject:s], "script returned in list");

  [ucc removeAllUserScripts];
  EXPECT([[ucc userScripts] count] == 0, "scripts cleared");
}

static void test_WKUserContentController_handlers(void)
{
  fprintf(stderr, "[WKUserContentController message handlers]\n");
  WKUserContentController *ucc =
      [[[WKUserContentController alloc] init] autorelease];
  /* Use NSObject as a stand-in handler; we only need a non-nil object. */
  id handler = [[[NSObject alloc] init] autorelease];
  [ucc addScriptMessageHandler:(id <WKScriptMessageHandler>)handler name:@"foo"];
  [ucc addScriptMessageHandler:(id <WKScriptMessageHandler>)handler name:@"bar"];
  EXPECT([[ucc _handlers] count] == 2, "two handlers registered");
  [ucc removeScriptMessageHandlerForName:@"foo"];
  EXPECT([[ucc _handlers] count] == 1, "one after removeScriptMessageHandlerForName");
  [ucc removeAllScriptMessageHandlers];
  EXPECT([[ucc _handlers] count] == 0, "cleared by removeAll");
}

static void test_WKUserScript_copy(void)
{
  fprintf(stderr, "[WKUserScript copy]\n");
  WKUserScript *s =
      [[[WKUserScript alloc] initWithSource:@"42"
                              injectionTime:WKUserScriptInjectionTimeAtDocumentEnd
                           forMainFrameOnly:NO] autorelease];
  WKUserScript *c = [[s copy] autorelease];
  EXPECT([[s source] isEqualToString:[c source]], "source carried");
  EXPECT([s injectionTime] == [c injectionTime], "injectionTime carried");
  EXPECT([s isForMainFrameOnly] == [c isForMainFrameOnly], "forMainFrameOnly carried");
}

static void test_WKFindConfiguration_defaults(void)
{
  fprintf(stderr, "[WKFindConfiguration defaults]\n");
  WKFindConfiguration *fc = [[[WKFindConfiguration alloc] init] autorelease];
  EXPECT([fc wraps] == YES, "wraps defaults to YES");
  EXPECT([fc backwards] == NO, "backwards defaults to NO");
  EXPECT([fc caseSensitive] == NO, "caseSensitive defaults to NO");
}

static void test_WKContentWorld_singletons(void)
{
  fprintf(stderr, "[WKContentWorld singletons]\n");
  WKContentWorld *a = [WKContentWorld pageWorld];
  WKContentWorld *b = [WKContentWorld pageWorld];
  EXPECT(a == b, "pageWorld is singleton");
  WKContentWorld *x = [WKContentWorld worldWithName:@"my-world"];
  WKContentWorld *y = [WKContentWorld worldWithName:@"my-world"];
  EXPECT(x == y, "named worlds are interned");
  EXPECT([[x name] isEqualToString:@"my-world"], "name preserved");
}

static void test_WKWebViewConfiguration_schemeHandlers(void)
{
  fprintf(stderr, "[WKWebViewConfiguration scheme handlers]\n");
  WKWebViewConfiguration *c = [[[WKWebViewConfiguration alloc] init] autorelease];
  id handler = [[[NSObject alloc] init] autorelease];
  [c setURLSchemeHandler:(id <WKURLSchemeHandler>)handler forURLScheme:@"myapp"];
  EXPECT([c urlSchemeHandlerForURLScheme:@"myapp"] == handler,
         "scheme handler stored");
  EXPECT([c urlSchemeHandlerForURLScheme:@"MYAPP"] == handler,
         "scheme lookup is case insensitive");
  [c setURLSchemeHandler:nil forURLScheme:@"myapp"];
  EXPECT([c urlSchemeHandlerForURLScheme:@"myapp"] == nil,
         "scheme handler cleared with nil");
}


static void test_WKBackForwardList_itemAtIndex(void)
{
  fprintf(stderr, "[WKBackForwardList itemAtIndex]\n");
  WKBackForwardList *list = [[[WKBackForwardList alloc] init] autorelease];
  NSURL *u1 = [NSURL URLWithString:@"http://a.example/"];
  NSURL *u2 = [NSURL URLWithString:@"http://b.example/"];
  NSURL *u3 = [NSURL URLWithString:@"http://c.example/"];
  [list _appendItem:[[[WKBackForwardListItem alloc]
      _initWithURL:u1 initialURL:u1 title:@"A"] autorelease]];
  [list _appendItem:[[[WKBackForwardListItem alloc]
      _initWithURL:u2 initialURL:u2 title:@"B"] autorelease]];
  [list _appendItem:[[[WKBackForwardListItem alloc]
      _initWithURL:u3 initialURL:u3 title:@"C"] autorelease]];
  EXPECT([[[list itemAtIndex:0] URL] isEqual:u3], "itemAtIndex:0 = current");
  EXPECT([[[list itemAtIndex:-1] URL] isEqual:u2], "itemAtIndex:-1 = back");
  EXPECT([[[list itemAtIndex:-2] URL] isEqual:u1], "itemAtIndex:-2 = back-2");
  EXPECT([list itemAtIndex:-3] == nil, "itemAtIndex out of range = nil");
  EXPECT([list itemAtIndex:1] == nil, "no forward yet");
  EXPECT([[list backList] count] == 2, "backList count");
  EXPECT([[list forwardList] count] == 0, "forwardList empty");
}

static void test_WKBackForwardListItem(void)
{
  fprintf(stderr, "[WKBackForwardListItem fields]\n");
  NSURL *initial = [NSURL URLWithString:@"http://a.example/"];
  NSURL *current = [NSURL URLWithString:@"http://a.example/page2"];
  WKBackForwardListItem *it = [[[WKBackForwardListItem alloc]
      _initWithURL:current initialURL:initial title:@"Page Two"] autorelease];
  EXPECT([[it URL] isEqual:current], "URL");
  EXPECT([[it initialURL] isEqual:initial], "initialURL distinct from URL");
  EXPECT([[it title] isEqualToString:@"Page Two"], "title");
}

static void test_WKPreferences_defaults(void)
{
  fprintf(stderr, "[WKPreferences defaults]\n");
  WKPreferences *p = [[[WKPreferences alloc] init] autorelease];
  EXPECT([p javaScriptEnabled] == YES, "JS enabled");
  EXPECT([p fraudulentWebsiteWarningEnabled] == YES, "fraud warning enabled");
  EXPECT([p javaScriptCanOpenWindowsAutomatically] == NO, "JS popups off");
  EXPECT([p minimumFontSize] == 0.0, "min font size 0");
  EXPECT([p isElementFullscreenEnabled] == NO, "fullscreen off");
  EXPECT([p isTextInteractionEnabled] == YES, "text interaction on");
  EXPECT([p shouldPrintBackgrounds] == NO, "print backgrounds off");
}

static void test_WKPreferences_mutations(void)
{
  fprintf(stderr, "[WKPreferences mutations]\n");
  WKPreferences *p = [[[WKPreferences alloc] init] autorelease];
  [p setJavaScriptEnabled:NO];
  EXPECT([p javaScriptEnabled] == NO, "JS off after set");
  [p setMinimumFontSize:12.0];
  EXPECT([p minimumFontSize] == 12.0, "min font 12");
  [p setShouldPrintBackgrounds:YES];
  EXPECT([p shouldPrintBackgrounds] == YES, "print bg on");
}

static void test_WKWebsiteDataStore(void)
{
  fprintf(stderr, "[WKWebsiteDataStore]\n");
  WKWebsiteDataStore *a = [WKWebsiteDataStore defaultDataStore];
  WKWebsiteDataStore *b = [WKWebsiteDataStore defaultDataStore];
  EXPECT(a == b, "defaultDataStore is a singleton");
  EXPECT([a isPersistent] == YES, "default is persistent");
  WKWebsiteDataStore *eph = [WKWebsiteDataStore nonPersistentDataStore];
  EXPECT([eph isPersistent] == NO, "nonPersistent is not persistent");
  EXPECT(eph != a, "nonPersistent is distinct from default");
  NSSet *types = [WKWebsiteDataStore allWebsiteDataTypes];
  EXPECT([types count] >= 5, "allWebsiteDataTypes has multiple entries");
  EXPECT([types containsObject:@"WKWebsiteDataTypeCookies"], "cookies type listed");
  unsigned mapped = [WKWebsiteDataStore _wpeDataTypesFromSet:
      [NSSet setWithObjects:@"WKWebsiteDataTypeDiskCache",
                            @"WKWebsiteDataTypeCookies",
                            @"WKWebsiteDataTypeUnsupported", nil]];
  EXPECT((mapped & (1u << 1)) != 0, "disk cache maps to WPE disk cache");
  EXPECT((mapped & (1u << 6)) != 0, "cookies map to WPE cookies");
  EXPECT(mapped == ((1u << 1) | (1u << 6)),
         "unsupported types are ignored");
  EXPECT([WKWebsiteDataStore _wpeTimeSpanFromDate:nil] == 0,
         "nil date maps to clear all");
  EXPECT([WKWebsiteDataStore _wpeTimeSpanFromDate:[NSDate distantPast]] == 0,
         "distantPast maps to clear all");
  EXPECT([WKWebsiteDataStore _wpeTimeSpanFromDate:
      [NSDate dateWithTimeIntervalSince1970:0]] == 0,
         "the 1970 date maps to clear all");
  long long recent = [WKWebsiteDataStore _wpeTimeSpanFromDate:
      [NSDate dateWithTimeIntervalSinceNow:-10]];
  EXPECT(recent >= 9990000 && recent <= 11000000,
         "past date maps to elapsed microseconds");
}

static void test_WKWebsiteDataStore_cookieStore(void)
{
  fprintf(stderr, "[WKWebsiteDataStore httpCookieStore]\n");
  WKHTTPCookieStore *cs1 =
      [[WKWebsiteDataStore defaultDataStore] httpCookieStore];
  WKHTTPCookieStore *cs2 =
      [[WKWebsiteDataStore defaultDataStore] httpCookieStore];
  EXPECT(cs1 != nil, "cookie store exists");
  EXPECT(cs1 == cs2, "cookie store is cached on the data store");
}

static void test_WKWebsiteDataStore_ephemeralSession(void)
{
  fprintf(stderr, "[WKWebsiteDataStore network session]\n");
  WKWebsiteDataStore *def = [WKWebsiteDataStore defaultDataStore];
  WKWebsiteDataStore *eph = [WKWebsiteDataStore nonPersistentDataStore];
  WKWebsiteDataStore *eph2 = [WKWebsiteDataStore nonPersistentDataStore];
  void *ds = [def _networkSession];
  void *es = [eph _networkSession];
  EXPECT(ds != NULL, "default store has a session");
  EXPECT(webkit_network_session_is_ephemeral(ds) == 0, "default session is persistent");
  EXPECT(es != NULL, "nonPersistent store has a session");
  EXPECT(es != ds, "nonPersistent store doesn't use the default session");
  EXPECT(webkit_network_session_is_ephemeral(es) != 0, "nonPersistent session is ephemeral (in memory only)");
  EXPECT([eph _networkSession] == es, "the session is kept on the store");
  EXPECT([eph2 _networkSession] != es, "each nonPersistent store has its own session");
  EXPECT([eph httpCookieStore] != [def httpCookieStore], "nonPersistent cookie store is its own");
}

static void test_WKWebsiteDataStore_clear_withoutTypes(void)
{
  fprintf(stderr, "[WKWebsiteDataStore removeDataOfTypes empty]\n");
  __block BOOL completed = NO;
  [[WKWebsiteDataStore defaultDataStore]
      removeDataOfTypes:[NSSet set]
          modifiedSince:[NSDate distantPast]
      completionHandler:^{ completed = YES; }];
  EXPECT(completed, "empty type set completes without WPE operation");

}

/* Spin the run loop, with WebKit's GLib pump running, until *flag or 10 s. */
extern void GSWebKitEnsureGLibPump(void);
static BOOL spinUntil(volatile BOOL *flag)
{
  GSWebKitEnsureGLibPump();
  NSDate *end = [NSDate dateWithTimeIntervalSinceNow:10];
  while (!*flag && [end timeIntervalSinceNow] > 0) {
    [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                             beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
  }
  return *flag;
}

static NSUInteger cookieCount(WKHTTPCookieStore *cs)
{
  __block NSUInteger n = NSNotFound;
  __block BOOL done = NO;
  [cs getAllCookies:^(NSArray *cookies) { n = [cookies count]; done = YES; }];
  spinUntil(&done);
  return n;
}

/* removeDataOfTypes: really reaches WebKit, on this store's own session,
 * and honours modifiedSince: (a future date removes nothing). */
static void test_WKWebsiteDataStore_clear_cookies(void)
{
  fprintf(stderr, "[WKWebsiteDataStore removeDataOfTypes cookies]\n");
  WKWebsiteDataStore *eph = [WKWebsiteDataStore nonPersistentDataStore];
  WKHTTPCookieStore *cs = [eph httpCookieStore];
  NSHTTPCookie *c = [NSHTTPCookie cookieWithProperties:@{
      NSHTTPCookieName: @"k", NSHTTPCookieValue: @"v",
      NSHTTPCookieDomain: @"example.test", NSHTTPCookiePath: @"/",
      NSHTTPCookieExpires: [NSDate dateWithTimeIntervalSinceNow:3600] }];
  __block BOOL done = NO;
  [cs setCookie:c completionHandler:^{ done = YES; }];
  EXPECT(spinUntil(&done), "cookie set");
  EXPECT(cookieCount(cs) == 1, "the store holds one cookie");

  NSSet *types = [NSSet setWithObject:@"WKWebsiteDataTypeCookies"];
  done = NO;
  [eph removeDataOfTypes:types
           modifiedSince:[NSDate dateWithTimeIntervalSinceNow:3600]
       completionHandler:^{ done = YES; }];
  EXPECT(spinUntil(&done), "a future date completes");
  EXPECT(cookieCount(cs) == 1, "a future date removes nothing");

  done = NO;
  [eph removeDataOfTypes:types
           modifiedSince:[NSDate distantPast]
       completionHandler:^{ done = YES; }];
  EXPECT(spinUntil(&done), "distantPast completes");
  EXPECT(cookieCount(cs) == 0, "distantPast removes the cookie");
}

static void test_WKProcessPool(void)
{
  fprintf(stderr, "[WKProcessPool]\n");
  WKProcessPool *a = [[[WKProcessPool alloc] init] autorelease];
  WKProcessPool *b = [[[WKProcessPool alloc] init] autorelease];
  EXPECT(a != nil, "alloc/init returns object");
  EXPECT(a != b, "distinct instances are distinct identities");
}

static void test_WKSecurityOrigin(void)
{
  fprintf(stderr, "[WKSecurityOrigin]\n");
  WKSecurityOrigin *o = [[[WKSecurityOrigin alloc]
      _initWithProtocol:@"https" host:@"example.com" port:443] autorelease];
  EXPECT([[o protocol] isEqualToString:@"https"], "protocol carried");
  EXPECT([[o host] isEqualToString:@"example.com"], "host carried");
  EXPECT([o port] == 443, "port carried");
}

static void test_WKFrameInfo(void)
{
  fprintf(stderr, "[WKFrameInfo]\n");
  WKSecurityOrigin *o = [[[WKSecurityOrigin alloc]
      _initWithProtocol:@"https" host:@"example.com" port:443] autorelease];
  NSURLRequest *r = [NSURLRequest requestWithURL:
      [NSURL URLWithString:@"https://example.com/path"]];
  WKFrameInfo *f = [[[WKFrameInfo alloc]
      _initWithMainFrame:YES request:r securityOrigin:o webView:nil] autorelease];
  EXPECT([f isMainFrame] == YES, "main frame flag");
  EXPECT([f request] == r || [[[f request] URL] isEqual:[r URL]], "request carried");
  EXPECT([[f securityOrigin] host] != nil, "origin carried");

  WKFrameInfo *copy = [[f copy] autorelease];
  EXPECT([copy isMainFrame] == YES, "copy carries mainFrame");
  EXPECT([[[copy securityOrigin] host] isEqualToString:@"example.com"],
         "copy carries origin");
}

static void test_WKNavigation(void)
{
  fprintf(stderr, "[WKNavigation]\n");
  NSURLRequest *r = [NSURLRequest requestWithURL:
      [NSURL URLWithString:@"https://x.example/"]];
  WKNavigation *n = [[[WKNavigation alloc]
      _initWithRequest:r identifier:42] autorelease];
  EXPECT([[[n request] URL] isEqual:[r URL]], "request URL carried");
  EXPECT([n _identifier] == 42, "identifier carried");
}

static void test_WKNavigationAction(void)
{
  fprintf(stderr, "[WKNavigationAction]\n");
  NSURLRequest *r = [NSURLRequest requestWithURL:
      [NSURL URLWithString:@"https://x.example/"]];
  WKNavigationAction *a = [[[WKNavigationAction alloc]
      _initWithRequest:r
        navigationType:WKNavigationTypeLinkActivated
           sourceFrame:nil
           targetFrame:nil] autorelease];
  EXPECT([a navigationType] == WKNavigationTypeLinkActivated, "type");
  EXPECT([[[a request] URL] isEqual:[r URL]], "request");
  EXPECT([a shouldPerformDownload] == NO, "default not download");
}

static void test_WKNavigationResponse(void)
{
  fprintf(stderr, "[WKNavigationResponse]\n");
  NSURLResponse *resp = [[[NSURLResponse alloc]
      initWithURL:[NSURL URLWithString:@"https://x.example/"]
         MIMEType:@"text/html"
   expectedContentLength:100
   textEncodingName:@"utf-8"] autorelease];
  WKNavigationResponse *r = [[[WKNavigationResponse alloc]
      _initWithResponse:resp forMainFrame:YES canShowMIMEType:YES] autorelease];
  EXPECT([r isForMainFrame] == YES, "main frame");
  EXPECT([r canShowMIMEType] == YES, "can show");
  EXPECT([[[r response] MIMEType] isEqualToString:@"text/html"], "MIME");
}

static void test_WKScriptMessage(void)
{
  fprintf(stderr, "[WKScriptMessage]\n");
  WKSecurityOrigin *o = [[[WKSecurityOrigin alloc]
      _initWithProtocol:@"https" host:@"x.example" port:443] autorelease];
  WKFrameInfo *f = [[[WKFrameInfo alloc]
      _initWithMainFrame:YES request:nil securityOrigin:o webView:nil] autorelease];
  WKScriptMessage *m = [[[WKScriptMessage alloc]
      _initWithName:@"bridge"
               body:@"hello"
            webView:nil
          frameInfo:f
              world:[WKContentWorld pageWorld]] autorelease];
  EXPECT([[m name] isEqualToString:@"bridge"], "name");
  EXPECT([[m body] isEqualToString:@"hello"], "body");
  EXPECT([m frameInfo] == f, "frameInfo");
  EXPECT([m world] == [WKContentWorld pageWorld], "world");
}

static void test_WKError_domain(void)
{
  fprintf(stderr, "[WKError]\n");
  EXPECT([WKErrorDomain isEqualToString:@"WKErrorDomain"], "domain string");
  /* Enum sanity-check */
  EXPECT(WKErrorUnknown == 1, "Unknown is 1");
  EXPECT([WebKitErrorDomain isEqualToString:@"WebKitErrorDomain"], "WebKitErrorDomain string, as on macOS");
  EXPECT(WebKitErrorCannotShowMIMEType == 100 && WebKitErrorCannotShowURL == 101
         && WebKitErrorFrameLoadInterruptedByPolicyChange == 102,
         "WebKitErrorDomain codes are macOS's");
  EXPECT(WKErrorJavaScriptExceptionOccurred == 4, "JS exception is 4");
}

static void test_WKSnapshotConfiguration_copy(void)
{
  fprintf(stderr, "[WKSnapshotConfiguration]\n");
  WKSnapshotConfiguration *s = [[[WKSnapshotConfiguration alloc] init] autorelease];
  EXPECT([s afterScreenUpdates] == YES, "default afterScreenUpdates");
  [s setRect:NSMakeRect(10, 20, 300, 400)];
  [s setSnapshotWidth:640];
  WKSnapshotConfiguration *c = [[s copy] autorelease];
  EXPECT(NSEqualRects([c rect], [s rect]), "rect carried");
  EXPECT([c snapshotWidth] == 640, "width carried");
  EXPECT([c afterScreenUpdates] == YES, "afterScreenUpdates carried");
}

static void test_WKPDFConfiguration_copy(void)
{
  fprintf(stderr, "[WKPDFConfiguration]\n");
  WKPDFConfiguration *p = [[[WKPDFConfiguration alloc] init] autorelease];
  [p setRect:NSMakeRect(0, 0, 612, 792)];
  [p setAllowTransparentBackground:YES];
  WKPDFConfiguration *c = [[p copy] autorelease];
  EXPECT(NSEqualRects([c rect], [p rect]), "rect carried");
  EXPECT([c allowTransparentBackground] == YES, "alpha bg carried");
}

static void test_WKFindConfiguration_copy(void)
{
  fprintf(stderr, "[WKFindConfiguration copy]\n");
  WKFindConfiguration *f = [[[WKFindConfiguration alloc] init] autorelease];
  [f setBackwards:YES];
  [f setCaseSensitive:YES];
  [f setWraps:NO];
  WKFindConfiguration *c = [[f copy] autorelease];
  EXPECT([c backwards] == YES, "backwards");
  EXPECT([c caseSensitive] == YES, "caseSensitive");
  EXPECT([c wraps] == NO, "wraps");
}

static void test_WKFindResult(void)
{
  fprintf(stderr, "[WKFindResult]\n");
  /* Internal initializer is exposed through GSWebKitInternal.h so the
   * test re-declares it the same way the production callsite does. */
  Class cls = [WKFindResult class];
  EXPECT(cls != nil, "class exists");
}

/* Apple's selector is findString:withConfiguration:completionHandler:;
 * the earlier name must still work, by forwarding to it. */
@interface _TestFindView : WKWebView
{
@public
  int calls;
  NSString *lastString;
  WKFindConfiguration *lastConfig;
}
@end
@implementation _TestFindView
- (void)findString:(NSString *)string
 withConfiguration:(WKFindConfiguration *)configuration
 completionHandler:(void (^)(WKFindResult *))completionHandler
{
  calls++;
  lastString = string;
  lastConfig = configuration;
  if (completionHandler) completionHandler(nil);
}
@end

static void test_WKWebView_findSelectorNames(void)
{
  fprintf(stderr, "[WKWebView find selector names]\n");
  EXPECT([WKWebView instancesRespondToSelector:
           @selector(findString:withConfiguration:completionHandler:)],
         "responds to Apple's findString:withConfiguration:completionHandler:");
  EXPECT([WKWebView instancesRespondToSelector:
           @selector(findString:configuration:completionHandler:)],
         "still responds to the earlier findString:configuration:completionHandler:");

  _TestFindView *v = [_TestFindView alloc];   /* deliberately leaked: never initialised */
  WKFindConfiguration *fc = [[[WKFindConfiguration alloc] init] autorelease];
  __block int handled = 0;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  [v findString:@"needle" configuration:fc completionHandler:^(WKFindResult *r) {
    (void)r; handled++;
  }];
#pragma clang diagnostic pop
  EXPECT(v->calls == 1, "earlier name forwards to Apple's");
  EXPECT([v->lastString isEqualToString:@"needle"], "forwards the string");
  EXPECT(v->lastConfig == fc, "forwards the configuration");
  EXPECT(handled == 1, "forwards the completion handler");
}

/* Which download belongs to which response.  The host methods the
 * engine calls, declared here as the backend sees them. */
@interface WKWebView (TestDownloadHost)
- (void)backend:(id)backend
    decidePolicyForResponse:(NSURLResponse *)response
                  mainFrame:(BOOL)mainFrame
            canShowMIMEType:(BOOL)canShow
                   decision:(void (^)(NSInteger policy))decide;
- (void)backend:(id)backend didStartDownload:(WKDownload *)download;
- (void)backendDidStartProvisionalNavigation:(id)backend;
@end
@interface WKDownload (TestInit)
- (instancetype)_initWithEngineHandle:(id)handle
                              request:(NSURLRequest *)request
                              webView:(WKWebView *)webView;
@end

@interface _TestDownloadDelegate : NSObject <WKNavigationDelegate>
{
@public
  NSMutableArray *log;   /* "response <url> <n>" or "action <url>" */
  NSMutableArray *responses;
}
@end
@implementation _TestDownloadDelegate
- (void)webView:(WKWebView *)w
    decidePolicyForNavigationResponse:(WKNavigationResponse *)r
                      decisionHandler:(void (^)(WKNavigationResponsePolicy))h
{
  (void)w;
  [responses addObject:r];
  h(WKNavigationResponsePolicyDownload);
}
- (void)webView:(WKWebView *)w navigationResponse:(WKNavigationResponse *)r
    didBecomeDownload:(WKDownload *)d
{
  (void)w;
  [log addObject:[NSString stringWithFormat:@"response %@ %lu",
      [[[d originalRequest] URL] absoluteString],
      (unsigned long)[responses indexOfObjectIdenticalTo:r]]];
}
- (void)webView:(WKWebView *)w navigationAction:(WKNavigationAction *)a
    didBecomeDownload:(WKDownload *)d
{
  (void)w; (void)a;
  [log addObject:[NSString stringWithFormat:@"action %@",
      [[[d originalRequest] URL] absoluteString]]];
}
@end

static void download_decide(WKWebView *v, NSString *url)
{
  NSURLResponse *resp = [[[NSURLResponse alloc]
      initWithURL:[NSURL URLWithString:url] MIMEType:@"application/octet-stream"
      expectedContentLength:1 textEncodingName:nil] autorelease];
  [v backend:nil decidePolicyForResponse:resp mainFrame:YES canShowMIMEType:NO
    decision:^(NSInteger policy) { (void)policy; }];
}

/* Delegates are weak, as on Apple: the view never retains them, and a
 * delegate that has gone away reads as nil.  Each read is inside its own
 * pool, since a weak read retains and autoreleases.  Without zeroing weak
 * references (configure says so) only "not retained" can hold, and the
 * test says that zeroing was not checked rather than passing it.  It never
 * reads a pointer to a freed delegate there. */
/* The mode comes from configure (config.make), as for the library. */
#ifndef GSWK_ZEROING_WEAK
#  error "GSWK_ZEROING_WEAK is not set: run ./configure"
#endif

static id d6_nav(WKWebView *v)
{
  NSAutoreleasePool *p = [[NSAutoreleasePool alloc] init];
  id d = (id)[v navigationDelegate];
  [p release];
  return d;   /* compared only, never messaged */
}

static id d6_ui(WKWebView *v)
{
  NSAutoreleasePool *p = [[NSAutoreleasePool alloc] init];
  id d = (id)[v UIDelegate];
  [p release];
  return d;
}

static void test_WKWebView_weakDelegates(void)
{
  fprintf(stderr, "[WKWebView weak delegates]\n");
  WKWebView *v = [WKWebView alloc];   /* deliberately leaked: never initialised */
  NSObject *d1 = [[NSObject alloc] init];
  NSObject *d2 = [[NSObject alloc] init];
  NSUInteger before = [d1 retainCount];

  [v setNavigationDelegate:(id <WKNavigationDelegate>)d1];
  [v setUIDelegate:(id <WKUIDelegate>)d1];
  EXPECT([d1 retainCount] == before, "setting the delegates doesn't retain them");
  EXPECT(d6_nav(v) == d1 && d6_ui(v) == d1, "the delegates read back");

  /* Replacing one, then setting nil. */
  [v setNavigationDelegate:(id <WKNavigationDelegate>)d2];
  EXPECT(d6_nav(v) == d2 && d6_ui(v) == d1, "replacing navigationDelegate leaves UIDelegate alone");
  EXPECT([d1 retainCount] == before && [d2 retainCount] == before, "replacing retains neither");
  [v setUIDelegate:nil];
  EXPECT(d6_ui(v) == nil && d6_nav(v) == d2, "setting UIDelegate to nil clears only it");

  /* A replaced delegate going away doesn't touch the current one. */
  [v setUIDelegate:(id <WKUIDelegate>)d1];
  [v setUIDelegate:(id <WKUIDelegate>)d2];
  [d1 release];
  EXPECT(d6_ui(v) == d2 && d6_nav(v) == d2, "freeing a replaced delegate changes nothing");

#if GSWK_ZEROING_WEAK
  [d2 release];
  EXPECT(d6_nav(v) == nil, "a freed navigationDelegate reads as nil");
  EXPECT(d6_ui(v) == nil, "a freed UIDelegate reads as nil");
#else
  fprintf(stderr, "  NOT CHECKED zeroing: this build has no zeroing weak references"
                  " (see configure); clear delegates before freeing them\n");
  [v setNavigationDelegate:nil];
  [v setUIDelegate:nil];
  [d2 release];
#endif
}

/* The library and this test were built in the same weak-reference mode.
 * Read from the library's own ivars, so it needs nothing exported. */
static void test_weakMode_agrees(void)
{
  fprintf(stderr, "[weak-reference mode]\n");
  BOOL libNative = class_getInstanceVariable([WKScriptMessage class], "_webView") != NULL;
  BOOL libFallback = class_getInstanceVariable([WKScriptMessage class], "_webViewRef") != NULL;
  fprintf(stderr, "  library: %s; test: %s\n",
          libNative ? "native" : (libFallback ? "fallback" : "unknown"),
          GSWK_ZEROING_WEAK ? "native" : "fallback");
  EXPECT(libNative != libFallback, "the library has exactly one storage for webView");
  EXPECT(libNative == (GSWK_ZEROING_WEAK ? YES : NO), "the library and the test use the same mode");
#if GSWK_ZEROING_WEAK
  /* __weak ivars must be unregistered when their owner goes. */
  SEL destruct = sel_registerName(".cxx_destruct");
  EXPECT(class_respondsToSelector([WKScriptMessage class], destruct)
         && class_respondsToSelector([WKFrameInfo class], destruct)
         && class_respondsToSelector([WKDownload class], destruct),
         "classes with __weak ivars clean them up (.cxx_destruct)");
#endif
}

/* A message's or frame's webView is weak, as on Apple: holding one
 * doesn't keep the view, and once the view has gone it reads as nil.
 * The same in both modes. */
static id bp_view(id o)
{
  NSAutoreleasePool *p = [[NSAutoreleasePool alloc] init];
  id v = [o webView];
  [p release];
  return v;   /* compared only */
}

static void test_webView_backPointers(void)
{
  fprintf(stderr, "[WKScriptMessage/WKFrameInfo webView]\n");
  WKWebView *v = [WKWebView alloc];   /* never initialised; released below */
  NSUInteger before = [v retainCount];
  WKFrameInfo *f = [[WKFrameInfo alloc]
      _initWithMainFrame:YES request:nil securityOrigin:nil webView:v];
  WKScriptMessage *m = [[WKScriptMessage alloc]
      _initWithName:@"bridge" body:@"x" webView:v frameInfo:f
              world:[WKContentWorld pageWorld]];
  /* Copy in its own pool: in native mode the copy's weak read of the view
   * autoreleases it, and that must drain before the view's life is checked. */
  WKFrameInfo *c;
  {
    NSAutoreleasePool *p = [[NSAutoreleasePool alloc] init];
    c = [f copy];   /* owned; released below */
    [p release];
  }
  EXPECT(bp_view(m) == v, "message webView is the view while it lives");
  EXPECT(bp_view(f) == v, "frame webView is the view while it lives");
  EXPECT(bp_view(c) == v, "a copied frame names the same view");
  EXPECT([v retainCount] == before, "holding them doesn't retain the view");

  /* One freed before the view: its weak storage must be cleaned up, and
   * the view's going must not touch it. */
  WKScriptMessage *early = [[WKScriptMessage alloc]
      _initWithName:@"early" body:nil webView:v frameInfo:nil
              world:[WKContentWorld pageWorld]];
  [early release];

  [v release];
  EXPECT(bp_view(m) == nil, "message webView is nil once the view has gone");
  EXPECT(bp_view(f) == nil, "frame webView is nil once the view has gone");
  EXPECT(bp_view(c) == nil, "copied frame webView is nil once the view has gone");
  WKFrameInfo *late;
  {
    NSAutoreleasePool *p = [[NSAutoreleasePool alloc] init];
    late = [c copy];   /* owned; released below */
    [p release];
  }
  EXPECT(bp_view(late) == nil, "a frame copied after the view has gone names none");
  WKScriptMessage *n = [[[WKScriptMessage alloc]
      _initWithName:@"n" body:nil webView:nil frameInfo:nil
              world:[WKContentWorld pageWorld]] autorelease];
  EXPECT(bp_view(n) == nil, "a message made without a view has none");
  [late release];
  [c release];
  [m release];
  [f release];
}

/* A download stops naming its view when the engine is done with it
 * (-_detach; the view's teardown detaches every running download).  With
 * zeroing weak references it also reads nil if the view goes first. */
@interface WKDownload (_TestDetach)
- (void)_detach;
@end

static void test_WKDownload_webView(void)
{
  fprintf(stderr, "[WKDownload webView]\n");
  NSURLRequest *req = [NSURLRequest requestWithURL:[NSURL URLWithString:@"http://h/d.bin"]];
  WKWebView *v = [WKWebView alloc];   /* never initialised; released below in native mode */
  WKDownload *d = [[[WKDownload alloc] _initWithEngineHandle:nil request:req
                                                     webView:v] autorelease];
  EXPECT(bp_view(d) == v, "a download names its view");
  [d _detach];
  EXPECT(bp_view(d) == nil, "a detached download names none");
#if GSWK_ZEROING_WEAK
  WKDownload *e = [[[WKDownload alloc] _initWithEngineHandle:nil request:req
                                                     webView:v] autorelease];
  [v release];
  EXPECT(bp_view(e) == nil, "a download whose view went first names none");
#else
  fprintf(stderr, "  NOT CHECKED view freed before detach: fallback mode relies on"
                  " the view's teardown detaching its downloads\n");
#endif
}

/* Find completions and the backend's lifetime (GSWebKitWPE.m).  The test
 * drives an uninitialised backend: no engine, so no search ever really
 * starts.  A test-only subclass records when the backend is freed and
 * whether -_startNextFind ever reaches it afterwards. */
@interface NSObject (_TestFind)
- (void)_findFinished:(BOOL)found;
- (void)shutdown;
- (void)findString:(NSString *)text
         backwards:(BOOL)backwards
     caseSensitive:(BOOL)caseSensitive
             wraps:(BOOL)wraps
        completion:(void (^)(BOOL))completion;
@end

static BOOL g_fbDeallocated;
static int  g_fbStarts;
static BOOL g_fbStartAfterDealloc;
static IMP  g_fbSuperDealloc, g_fbSuperStart;

static void fb_dealloc(id self, SEL cmd)
{
  g_fbDeallocated = YES;
  ((void (*)(id, SEL))g_fbSuperDealloc)(self, cmd);
}

static void fb_startNextFind(id self, SEL cmd)
{
  g_fbStarts++;
  if (g_fbDeallocated) g_fbStartAfterDealloc = YES;
  ((void (*)(id, SEL))g_fbSuperStart)(self, cmd);
}

static Class fb_class(void)
{
  static Class c = Nil;
  if (c == Nil) {
    Class b = NSClassFromString(@"GSWebKitWPE");
    c = objc_allocateClassPair(b, "_TestFindBackend", 0);
    g_fbSuperDealloc = method_getImplementation(class_getInstanceMethod(b, @selector(dealloc)));
    g_fbSuperStart = method_getImplementation(class_getInstanceMethod(b, @selector(_startNextFind)));
    class_addMethod(c, @selector(dealloc), (IMP)fb_dealloc,
        method_getTypeEncoding(class_getInstanceMethod(b, @selector(dealloc))));
    class_addMethod(c, @selector(_startNextFind), (IMP)fb_startNextFind,
        method_getTypeEncoding(class_getInstanceMethod(b, @selector(_startNextFind))));
    objc_registerClassPair(c);
  }
  g_fbDeallocated = NO;
  g_fbStarts = 0;
  g_fbStartAfterDealloc = NO;
  return c;
}

/* A request as -findString:… makes one, with its completion. */
static id fb_request(void (^completion)(BOOL))
{
  id r = [[[NSClassFromString(@"_GSWPEFindRequest") alloc] init] autorelease];
  void (^b)(BOOL) = Block_copy(completion);
  [r setValue:b forKey:@"block"];
  Block_release(b);
  return r;
}

static void test_find_completionLifetime(void)
{
  fprintf(stderr, "[find completions and the backend's lifetime]\n");
  NSAutoreleasePool *outer = [[NSAutoreleasePool alloc] init];
  NSMutableArray *log = [NSMutableArray array];

  /* a: the app frees the backend's owner inside the completion. */
  {
    __block id victim = [fb_class() alloc];
    id b = victim;
    [b setValue:fb_request(^(BOOL found) {
      [log addObject:[NSString stringWithFormat:@"active %d", found]];
      [victim release];
    }) forKey:@"_findActive"];
    NSAutoreleasePool *p = [[NSAutoreleasePool alloc] init];
    [b _findFinished:YES];
    EXPECT(!g_fbDeallocated, "a: the backend outlives a completion that frees it");
    [p release];
    EXPECT([log count] == 1, "a: the completion ran exactly once");
    EXPECT(g_fbStarts == 1 && !g_fbStartAfterDealloc,
           "a: the next search is tried on a live backend");
    EXPECT(g_fbDeallocated, "a: then the backend goes, when the handler's pool drains");
  }

  /* b: searches waiting behind it each get one NO, in order, at teardown. */
  {
    [log removeAllObjects];
    __block id victim = [fb_class() alloc];
    id b = victim;
    NSMutableArray *queue = [NSMutableArray arrayWithObjects:
        fb_request(^(BOOL found) { [log addObject:[NSString stringWithFormat:@"q1 %d", found]]; }),
        fb_request(^(BOOL found) { [log addObject:[NSString stringWithFormat:@"q2 %d", found]]; }),
        nil];
    [b setValue:queue forKey:@"_findQueue"];
    [b setValue:fb_request(^(BOOL found) {
      [log addObject:[NSString stringWithFormat:@"active %d", found]];
      [victim release];
    }) forKey:@"_findActive"];
    NSAutoreleasePool *p = [[NSAutoreleasePool alloc] init];
    [b _findFinished:YES];
    [p release];
    EXPECT(([log isEqual:[NSArray arrayWithObjects:@"active 1", @"q1 0", @"q2 0", nil]]),
           "b: each waiting search answers NO once, in order, after the active one");
    EXPECT(g_fbStarts == 1 && !g_fbStartAfterDealloc, "b: the next search is tried on a live backend");
    EXPECT(g_fbDeallocated, "b: then the backend goes");
  }

  /* c: a search asked for inside a completion, after teardown, answers NO
   * at once and starts nothing; the completion still runs once. */
  {
    [log removeAllObjects];
    __block id b = [fb_class() alloc];   /* __block: the completion mustn't retain it */
    [b setValue:fb_request(^(BOOL found) {
      [log addObject:[NSString stringWithFormat:@"active %d", found]];
      [b shutdown];
      [b findString:@"again" backwards:NO caseSensitive:NO wraps:YES
         completion:^(BOOL again) {
        [log addObject:[NSString stringWithFormat:@"again %d", again]];
      }];
    }) forKey:@"_findActive"];
    NSUInteger before = [b retainCount];
    NSAutoreleasePool *p = [[NSAutoreleasePool alloc] init];
    [b _findFinished:YES];
    [p release];
    EXPECT(([log isEqual:[NSArray arrayWithObjects:@"active 1", @"again 0", nil]]),
           "c: a search asked for after teardown answers NO at once, exactly once");
    EXPECT([b valueForKey:@"_findActive"] == nil, "c: nothing is left running");
    EXPECT([b retainCount] == before && !g_fbDeallocated,
           "c: the backend's retain count is back where it was");
    [b release];
    EXPECT(g_fbDeallocated, "c: and it goes when its owner lets go");
  }

  [outer release];
}

static void download_start(WKWebView *v, NSString *url)
{
  NSURLRequest *req = [NSURLRequest requestWithURL:[NSURL URLWithString:url]];
  WKDownload *d = [[[WKDownload alloc] _initWithEngineHandle:nil request:req
                                                     webView:v] autorelease];
  [v backend:nil didStartDownload:d];
}

static void test_WKWebView_downloadResponseMatching(void)
{
  fprintf(stderr, "[WKWebView download/response matching]\n");
  _TestDownloadDelegate *dl = [[[_TestDownloadDelegate alloc] init] autorelease];
  dl->log = [NSMutableArray array];
  dl->responses = [NSMutableArray array];
  WKWebView *v = [WKWebView alloc];   /* deliberately leaked: never initialised */
  [v setNavigationDelegate:dl];

  /* Two responses for the same URL, then their two downloads. */
  download_decide(v, @"http://h/a.bin");
  download_decide(v, @"http://h/a.bin");
  download_start(v, @"http://h/a.bin");
  download_start(v, @"http://h/a.bin");
  EXPECT([dl->log count] == 2
         && [[dl->log objectAtIndex:0] isEqualToString:@"response http://h/a.bin 0"]
         && [[dl->log objectAtIndex:1] isEqualToString:@"response http://h/a.bin 1"],
         "repeated same-URL downloads each get their own response, in order");

  /* A third download of that URL has no response left. */
  download_start(v, @"http://h/a.bin");
  EXPECT([[dl->log lastObject] isEqualToString:@"action http://h/a.bin"],
         "a response is used only once");

  /* A response whose download never started is dropped when the next
   * navigation starts. */
  download_decide(v, @"http://h/b.bin");
  [v backendDidStartProvisionalNavigation:nil];
  download_start(v, @"http://h/b.bin");
  EXPECT([[dl->log lastObject] isEqualToString:@"action http://h/b.bin"],
         "a new navigation drops a response that never became a download");

  /* Stopping keeps it: WebKit still starts a download answered just
   * before a stop, and it belongs to its response. */
  download_decide(v, @"http://h/c.bin");
  [v stopLoading];
  download_start(v, @"http://h/c.bin");
  EXPECT([[dl->log lastObject] hasPrefix:@"response http://h/c.bin "],
         "a download answered before a stop still reaches its response");
  download_decide(v, @"http://h/c2.bin");
  [v stopLoading];
  [v backendDidStartProvisionalNavigation:nil];
  download_start(v, @"http://h/c2.bin");
  EXPECT([[dl->log lastObject] isEqualToString:@"action http://h/c2.bin"],
         "after a stop, the next navigation still drops it");

  /* Another URL's download doesn't take a waiting response. */
  download_decide(v, @"http://h/d.bin");
  download_start(v, @"http://h/e.bin");
  download_start(v, @"http://h/d.bin");
  EXPECT([[dl->log objectAtIndex:[dl->log count] - 2] isEqualToString:@"action http://h/e.bin"]
         && [[dl->log lastObject] hasPrefix:@"response http://h/d.bin "],
         "a download of another URL leaves the waiting response alone");
  [v setNavigationDelegate:nil];
}

static void test_WKUserScript_defaults(void)
{
  fprintf(stderr, "[WKUserScript content world default]\n");
  WKUserScript *s = [[[WKUserScript alloc]
      initWithSource:@"1+1"
       injectionTime:WKUserScriptInjectionTimeAtDocumentStart
    forMainFrameOnly:NO] autorelease];
  EXPECT([s contentWorld] == [WKContentWorld pageWorld],
         "defaults to pageWorld");
  WKUserScript *s2 = [[[WKUserScript alloc]
      initWithSource:@"2"
       injectionTime:WKUserScriptInjectionTimeAtDocumentEnd
    forMainFrameOnly:YES
        contentWorld:[WKContentWorld defaultClientWorld]] autorelease];
  EXPECT([s2 contentWorld] == [WKContentWorld defaultClientWorld],
         "explicit world honoured");
}

static void test_WKContentWorld_defaultClient(void)
{
  fprintf(stderr, "[WKContentWorld defaultClientWorld]\n");
  WKContentWorld *a = [WKContentWorld defaultClientWorld];
  WKContentWorld *b = [WKContentWorld defaultClientWorld];
  EXPECT(a == b, "defaultClientWorld is a singleton");
  EXPECT(a != [WKContentWorld pageWorld],
         "defaultClientWorld != pageWorld");
}

static void test_WKUserContentController_ruleList(void)
{
  fprintf(stderr, "[WKUserContentController rule lists]\n");
  WKUserContentController *ucc =
      [[[WKUserContentController alloc] init] autorelease];
  EXPECT([[ucc _ruleLists] count] == 0, "no rule lists initially");
  /* Add a stand-in rule list (constructor isn't public; verify the
   * collection-mutator API still works structurally). */
  Class cls = [WKContentRuleList class];
  EXPECT(cls != nil, "WKContentRuleList class exists");
  [ucc removeAllContentRuleLists];
  EXPECT([[ucc _ruleLists] count] == 0, "removeAll on empty is safe");
}

/* Adding or removing a rule list after a web view exists reaches that
 * view (and so the engine), as Mail's "Load images" needs; a view that
 * has gone away hears nothing. */
static void test_WKUserContentController_ruleListChanges(void)
{
  fprintf(stderr, "[WKUserContentController rule-list changes reach views]\n");
  WKUserContentController *ucc =
      [[[WKUserContentController alloc] init] autorelease];
  _TestRuleListView *v = [[_TestRuleListView new] autorelease];
  WKContentRuleList *rl =
      [[[WKContentRuleList alloc] _initWithIdentifier:@"block-remote" filter:NULL] autorelease];
  [ucc _addWebView:(WKWebView *)v];

  [ucc addContentRuleList:rl];
  EXPECT(v->changes == 1 && [v->last count] == 1 && [v->last objectAtIndex:0] == rl,
         "add reaches the view with the list");
  [ucc addContentRuleList:rl];
  EXPECT(v->changes == 1 && [[ucc _ruleLists] count] == 1,
         "adding the same list twice is a no-op");
  [ucc removeContentRuleList:rl];
  EXPECT(v->changes == 2 && [v->last count] == 0,
         "remove reaches the view with no lists");
  [ucc removeContentRuleList:rl];
  EXPECT(v->changes == 2, "removing an absent list is a no-op");
  [ucc addContentRuleList:rl];
  [ucc removeAllContentRuleLists];
  EXPECT(v->changes == 4 && [v->last count] == 0, "removeAll reaches the view");

  [ucc _removeWebView:(WKWebView *)v];
  [ucc addContentRuleList:rl];
  EXPECT(v->changes == 4, "a removed view hears nothing");
}

/* WKWebView turns the engine's policy question into
 * webView:decidePolicyForNavigationAction:decisionHandler:.  The view
 * is allocated but not initialised: this path uses only the delegate
 * and the current URL, and needs no engine. */
static void test_WKWebView_textInputClient(void)
{
  fprintf(stderr, "[WKWebView NSTextInputClient]\n");
  WKWebView *wv = [WKWebView alloc];   /* deliberately leaked: never initialised */
  EXPECT([WKWebView conformsToProtocol:@protocol(NSTextInputClient)],
         "WKWebView adopts NSTextInputClient");
  EXPECT([wv hasMarkedText] == NO, "no composition: hasMarkedText is NO");
  EXPECT([wv markedRange].location == NSNotFound, "no composition: markedRange is NSNotFound");
  EXPECT([wv selectedRange].location == NSNotFound, "selectedRange is NSNotFound (page text not mirrored)");
  EXPECT([[wv validAttributesForMarkedText] count] == 0, "no marked-text attributes");
  EXPECT([wv characterIndexForPoint:NSZeroPoint] == NSNotFound, "characterIndexForPoint: is NSNotFound");
}

static void test_WKWebView_navigationPolicy(void)
{
  fprintf(stderr, "[WKWebView navigation policy]\n");
  WKWebView *wv = [WKWebView alloc];   /* deliberately leaked: never initialised */
  NSURL *u = [NSURL URLWithString:@"https://example.org/a?b=1"];
  __block int answers = 0;
  __block NSInteger policy = -1;
  void (^decide)(NSInteger) = ^(NSInteger p) { answers++; policy = p; };

  EXPECT([wv backendWantsNavigationPolicy:nil] == NO, "no delegate: engine is not asked");
  _TestNoPolicyDelegate *none = [[_TestNoPolicyDelegate new] autorelease];
  [wv setNavigationDelegate:none];
  EXPECT([wv backendWantsNavigationPolicy:nil] == NO,
         "delegate without decidePolicy: engine is not asked");

  _TestPolicyDelegate *d = [[_TestPolicyDelegate new] autorelease];
  [wv setNavigationDelegate:d];
  EXPECT([wv backendWantsNavigationPolicy:nil] == YES, "policy delegate: engine asks");

  d->answer = WKNavigationActionPolicyCancel;
  [wv backend:nil decidePolicyForNavigationToURL:u
               navigationType:WKNavigationTypeLinkActivated
                  isNewWindow:NO decision:decide];
  EXPECT(d->calls == 1, "delegate asked once");
  EXPECT([d->asked navigationType] == WKNavigationTypeLinkActivated, "type LinkActivated");
  EXPECT([[[d->asked request] URL] isEqual:u], "request.URL is the link");
  EXPECT([d->asked targetFrame] != nil && [[d->asked targetFrame] isMainFrame],
         "same-window navigation targets the main frame");
  EXPECT(answers == 1 && policy == WKNavigationActionPolicyCancel, "Cancel cancels");

  d->answer = WKNavigationActionPolicyAllow;
  [wv backend:nil decidePolicyForNavigationToURL:u
               navigationType:WKNavigationTypeOther
                  isNewWindow:YES decision:decide];
  EXPECT([d->asked navigationType] == WKNavigationTypeOther, "type Other");
  EXPECT([d->asked targetFrame] == nil, "new-window request has no target frame");
  EXPECT(answers == 2 && policy == WKNavigationActionPolicyAllow, "Allow allows");

  d->answer = WKNavigationActionPolicyDownload;
  [wv backend:nil decidePolicyForNavigationToURL:u
               navigationType:WKNavigationTypeFormSubmitted
                  isNewWindow:NO decision:decide];
  EXPECT(answers == 3 && policy == WKNavigationActionPolicyDownload, "Download downloads");

  [wv setNavigationDelegate:nil];
}

/* A store operation completes with no web view in the process: the
 * first one starts the shared GLib pump.  Before, the pump belonged to
 * each view, so Mail's compile-before-any-view never completed.  Must
 * run before anything else in this tool starts the pump. */
static void test_WKContentRuleListStore_compileWithoutView(void)
{
  fprintf(stderr, "[WKContentRuleListStore compiles with no web view]\n");
  EXPECT(GSWebKitGLibPumpIsRunning() == NO, "pump not running before first use");
  NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:
      [NSString stringWithFormat:@"wktests-rules-%d", (int)getpid()]];
  [[NSFileManager defaultManager] createDirectoryAtPath:dir
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:NULL];
  WKContentRuleListStore *store =
      [WKContentRuleListStore storeForURL:[NSURL fileURLWithPath:dir]];
  __block BOOL done = NO;
  __block BOOL gotList = NO;
  [store compileContentRuleListForIdentifier:@"block-remote"
                      encodedContentRuleList:
      @"[{\"trigger\":{\"url-filter\":\"^https?://\"},\"action\":{\"type\":\"block\"}}]"
                           completionHandler:^(WKContentRuleList *list, NSError *error) {
    (void)error;
    gotList = (list != nil);
    done = YES;
  }];
  EXPECT(GSWebKitGLibPumpIsRunning(), "first store operation starts the pump");
  NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:10.0];
  while (!done && [deadline timeIntervalSinceNow] > 0) {
    [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                             beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
  }
  EXPECT(done, "compile completes with no web view (10 s limit)");
  EXPECT(gotList, "compile returns a rule list");
  [[NSFileManager defaultManager] removeItemAtPath:dir error:NULL];
}

static void test_WKWebpagePreferences(void)
{
  fprintf(stderr, "[WKWebpagePreferences]\n");
  WKWebViewConfiguration *c = [[[WKWebViewConfiguration alloc] init] autorelease];
  WKWebpagePreferences *p = [c defaultWebpagePreferences];
  EXPECT(p != nil, "configuration has default webpage preferences");
  EXPECT([p allowsContentJavaScript] == YES, "content JavaScript allowed by default");
  [p setAllowsContentJavaScript:NO];
  EXPECT([[c defaultWebpagePreferences] allowsContentJavaScript] == NO,
         "the getter's object is the configuration's own (mutable in place)");
  WKWebViewConfiguration *d = [[c copy] autorelease];
  EXPECT([[d defaultWebpagePreferences] allowsContentJavaScript] == NO,
         "configuration copy keeps allowsContentJavaScript");
  EXPECT([d defaultWebpagePreferences] != [c defaultWebpagePreferences],
         "configuration copy has its own webpage preferences");
  [c setDefaultWebpagePreferences:nil];
  EXPECT([[c defaultWebpagePreferences] allowsContentJavaScript] == YES,
         "setting nil resets to defaults");
}

static void test_WKContentRuleListStore(void)
{
  fprintf(stderr, "[WKContentRuleListStore]\n");
  WKContentRuleListStore *a = [WKContentRuleListStore defaultStore];
  WKContentRuleListStore *b = [WKContentRuleListStore defaultStore];
  EXPECT(a == b, "defaultStore is a singleton");
  EXPECT(a != nil, "defaultStore exists");
  NSURL *tmp = [NSURL fileURLWithPath:NSTemporaryDirectory()];
  WKContentRuleListStore *c = [WKContentRuleListStore storeForURL:tmp];
  EXPECT(c != nil, "storeForURL non-nil for valid path");
  EXPECT(c != a, "storeForURL is distinct from default");
}

static void test_WKDownload(void)
{
  fprintf(stderr, "[WKDownload]\n");
  /* WKDownload is normally constructed by the engine; here we just
   * confirm the class loads and the public surface exists. */
  Class cls = [WKDownload class];
  EXPECT(cls != nil, "WKDownload class exists");
  EXPECT([cls instancesRespondToSelector:@selector(cancel:)], "responds to cancel:");
  EXPECT([cls instancesRespondToSelector:@selector(progress)], "responds to progress");
  EXPECT([cls instancesRespondToSelector:@selector(originalRequest)],
         "responds to originalRequest");
}

static void test_WKWebViewConfiguration_processPool_swap(void)
{
  fprintf(stderr, "[WKWebViewConfiguration processPool swap]\n");
  WKWebViewConfiguration *c = [[[WKWebViewConfiguration alloc] init] autorelease];
  WKProcessPool *originalPool = [c processPool];
  WKProcessPool *newPool = [[[WKProcessPool alloc] init] autorelease];
  [c setProcessPool:newPool];
  EXPECT([c processPool] == newPool, "process pool replaced");
  EXPECT([c processPool] != originalPool, "no longer points at the default");
}

static void test_WKWebViewConfiguration_websiteDataStore_swap(void)
{
  fprintf(stderr, "[WKWebViewConfiguration websiteDataStore swap]\n");
  WKWebViewConfiguration *c = [[[WKWebViewConfiguration alloc] init] autorelease];
  WKWebsiteDataStore *eph = [WKWebsiteDataStore nonPersistentDataStore];
  [c setWebsiteDataStore:eph];
  EXPECT([c websiteDataStore] == eph, "websiteDataStore replaced");
  EXPECT([[c websiteDataStore] isPersistent] == NO, "set ephemeral persists");
}

static void test_WKBackForwardList_setCurrentIndex(void)
{
  fprintf(stderr, "[WKBackForwardList setCurrentIndex]\n");
  WKBackForwardList *list = [[[WKBackForwardList alloc] init] autorelease];
  NSURL *u1 = [NSURL URLWithString:@"http://a/"];
  NSURL *u2 = [NSURL URLWithString:@"http://b/"];
  NSURL *u3 = [NSURL URLWithString:@"http://c/"];
  [list _appendItem:[[[WKBackForwardListItem alloc] _initWithURL:u1 initialURL:u1 title:@"A"] autorelease]];
  [list _appendItem:[[[WKBackForwardListItem alloc] _initWithURL:u2 initialURL:u2 title:@"B"] autorelease]];
  [list _appendItem:[[[WKBackForwardListItem alloc] _initWithURL:u3 initialURL:u3 title:@"C"] autorelease]];
  /* Currently at index 2 (C).  Move back to index 0 (A). */
  [list _setCurrentIndex:0];
  EXPECT([[[list currentItem] URL] isEqual:u1], "currentItem after setIndex 0");
  EXPECT([[list forwardList] count] == 2, "two items forward");
  EXPECT([[list backList] count] == 0, "no items back");
}


/* Stands in for a window, and records where the focus was sent. */
@interface _TestKeyWindow : NSObject
{
@public
  id firstResponder;
  NSMutableArray *moves;
}
@end
@implementation _TestKeyWindow
- (id)firstResponder { return firstResponder; }
- (void)_move:(NSString *)where
{
  [moves addObject:where];
  id old = firstResponder;
  firstResponder = nil;
  [old resignFirstResponder];
}
- (void)selectKeyViewFollowingView:(NSView *)v { [self _move:@"next"]; }
- (void)selectKeyViewPrecedingView:(NSView *)v { [self _move:@"previous"]; }
@end

/* Keeps the questions asked of the page, for the test to answer late. */
@interface _TestTabView : WKWebView
{
@public
  _TestKeyWindow *testWindow;
  NSMutableArray *questions;
}
@end
@implementation _TestTabView
- (NSWindow *)window { return (NSWindow *)testWindow; }
- (void)evaluateJavaScript:(NSString *)js
         completionHandler:(void (^)(id, NSError *))handler
{
  [questions addObject:[[handler copy] autorelease]];
}
@end

static _TestTabView *tab_view(void)
{
  _TestTabView *v = [_TestTabView alloc];   /* deliberately leaked: never initialised */
  v->testWindow = [_TestKeyWindow new];
  v->testWindow->moves = [NSMutableArray new];
  v->testWindow->firstResponder = v;
  v->questions = [NSMutableArray new];
  return v;
}

/* Presses Tab (or Shift-Tab), and waits until the view has asked the page. */
static void tab_press(_TestTabView *v, BOOL shift)
{
  unichar c = shift ? NSBackTabCharacter : NSTabCharacter;
  NSString *chars = [NSString stringWithCharacters:&c length:1];
  NSUInteger asked = [v->questions count];
  [v keyDown:[NSEvent keyEventWithType:NSKeyDown
                              location:NSZeroPoint
                         modifierFlags:shift ? NSShiftKeyMask : 0
                             timestamp:0
                          windowNumber:0
                               context:nil
                            characters:chars
           charactersIgnoringModifiers:chars
                             isARepeat:NO
                               keyCode:0]];
  NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:2];
  while ([v->questions count] == asked && [limit timeIntervalSinceNow] > 0) {
    [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                             beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
  }
}

static void tab_answer(_TestTabView *v, NSUInteger i, NSString *hasFocus)
{
  if (i >= [v->questions count]) return;
  void (^handler)(id, NSError *) = [v->questions objectAtIndex:i];
  handler(hasFocus, nil);
}

static void tab_wait(NSTimeInterval t)
{
  NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:t];
  while ([limit timeIntervalSinceNow] > 0) {
    [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                             beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
  }
}

static void test_WKWebView_tabLateAnswers(void)
{
  fprintf(stderr, "[test_WKWebView_tabLateAnswers]\n");
  int first;
  for (first = 0; first < 2; first++) {
    BOOL shift = (first == 1);
    NSString *own = shift ? @"previous" : @"next";
    NSString *other = shift ? @"next" : @"previous";

    /* One key, as a control. */
    _TestTabView *v = tab_view();
    tab_press(v, shift);
    EXPECT([v->questions count] == 1, "the page is asked after a Tab");
    tab_answer(v, 0, @"false");
    EXPECT([v->testWindow->moves isEqual:[NSArray arrayWithObject:own]],
            "a Tab out of the page goes its own way");

    /* Then the opposite key, before the first one's answer. */
    v = tab_view();
    tab_press(v, shift);
    tab_press(v, !shift);
    EXPECT([v->questions count] == 2, "each Tab asks the page");
    tab_answer(v, 0, @"false");
    EXPECT([v->testWindow->moves count] == 0,
            "a late answer about an earlier Tab doesn't move the focus");
    tab_answer(v, 1, @"false");
    EXPECT([v->testWindow->moves isEqual:[NSArray arrayWithObject:other]],
            "nor stop the newer Tab from moving it, its own way");

    /* Three alternating keys, answered in the opposite order. */
    v = tab_view();
    tab_press(v, shift);
    tab_press(v, !shift);
    tab_press(v, shift);
    tab_answer(v, 2, @"false");
    tab_answer(v, 1, @"false");
    tab_answer(v, 0, @"false");
    EXPECT([v->testWindow->moves isEqual:[NSArray arrayWithObject:own]],
            "of alternating Tabs, only the last moves the focus, once");

    /* A late "still has focus" starts no more checks. */
    v = tab_view();
    tab_press(v, shift);
    tab_press(v, !shift);
    tab_answer(v, 0, @"true");
    tab_wait(0.3);
    EXPECT([v->questions count] == 2,
            "a late answer about an earlier Tab starts no checks");

    /* The focus leaves and comes back before the answer. */
    v = tab_view();
    tab_press(v, shift);
    v->testWindow->firstResponder = nil;
    [v resignFirstResponder];
    v->testWindow->firstResponder = v;
    [v becomeFirstResponder];
    tab_answer(v, 0, @"false");
    EXPECT([v->testWindow->moves count] == 0,
            "an answer from before the view lost focus doesn't move it");
  }
}

/* Records what the page would be told about its view. */
@interface _TestActivityBackend : NSObject
{
@public
  NSMutableArray *told;
  int page;      /* what the page shows... */
  int painted;   /* ...showed when it last painted... */
  int taken;     /* ...and what the last snapshot shows */
}
@end
@implementation _TestActivityBackend
- (NSBitmapImageRep *)takeCurrentFrame { taken = painted; return nil; }
- (void)setVisible:(BOOL)v inWindow:(BOOL)w focused:(BOOL)f
{
  [told addObject:[NSString stringWithFormat:@"%@%@%@",
                   v ? @"v" : @"-", w ? @"w" : @"-", f ? @"f" : @"-"]];
}
@end

@interface _TestActivityWindow : NSObject
{
@public
  BOOL visible;
}
@end
@implementation _TestActivityWindow
- (BOOL)isVisible { return visible; }
@end

@interface WKWebView (_TestActivity)
- (void)_updateActivity;
- (void)_settleIfPainted;
- (void)backendFrameDidChange:(id)backend;
@end

@interface _TestActivityView : WKWebView
{
@public
  _TestActivityWindow *testWindow;
  BOOL hiddenAncestor;
}
@end
@implementation _TestActivityView
- (NSWindow *)window { return (NSWindow *)testWindow; }
- (BOOL)isHiddenOrHasHiddenAncestor { return hiddenAncestor; }
- (void)setNeedsDisplay:(BOOL)flag { (void)flag; }
@end

static void test_WKWebView_activity(void)
{
  fprintf(stderr, "[test_WKWebView_activity]\n");
  _TestActivityView *v = [_TestActivityView alloc];   /* deliberately leaked: never initialised */
  _TestActivityBackend *b = [_TestActivityBackend new];
  b->told = [NSMutableArray new];
  object_setIvar(v, class_getInstanceVariable([WKWebView class], "_backend"), b);
  _TestActivityWindow *w = [_TestActivityWindow new];
#define TOLD(n, what, why) \
    EXPECT([b->told count] == (n) && [[b->told lastObject] isEqual:(what)], why)

  [v _updateActivity];
  TOLD(1, @"---", "a new view says it is off screen and not focused");
  [v _updateActivity];
  TOLD(1, @"---", "and says it once");
  [v becomeFirstResponder];
  TOLD(2, @"--f", "focus doesn't make a windowless view visible");
  [v resignFirstResponder];
  TOLD(3, @"---", "nor does losing it");
  v->testWindow = w;
  [v _updateActivity];
  TOLD(4, @"-w-", "in a window that isn't on screen");
  [v becomeFirstResponder];
  TOLD(5, @"-wf", "focus doesn't make it visible there either");
  w->visible = YES;
  [v _updateActivity];
  TOLD(6, @"vwf", "the window comes on screen: visible, still focused");
  v->hiddenAncestor = YES;
  [v _updateActivity];
  TOLD(7, @"-wf", "a hidden ancestor hides it; its focus is reported as it is");
  [v resignFirstResponder];
  TOLD(8, @"-w-", "losing the focus doesn't make a hidden view visible");
  v->hiddenAncestor = NO;
  [v _updateActivity];
  TOLD(9, @"vw-", "shown again, unfocused");
  v->testWindow = nil;
  [v _updateActivity];
  TOLD(10, @"---", "taken out of the window");
  v->testWindow = w;
  [v _updateActivity];
  TOLD(11, @"vw-", "and put back");
#undef TOLD
}

/* Snapshots that overlap, with a page that paints when the test says. */
static void snap_paint(_TestActivityView *v, _TestActivityBackend *b)
{
  b->painted = b->page;
  [v backendFrameDidChange:nil];
}

/* Runs the run loop, and does what the GLib pump does for views, until
 * *answers is n or limit seconds have passed. */
static BOOL snap_wait(_TestActivityView *v, int *answers, int n, NSTimeInterval limit)
{
  NSDate *end = [NSDate dateWithTimeIntervalSinceNow:limit];
  while (*answers < n && [end timeIntervalSinceNow] > 0) {
    NSAutoreleasePool *pool = [NSAutoreleasePool new];
    [v _updateActivity];
    [v _settleIfPainted];
    @try {
      [[NSRunLoop currentRunLoop]
          runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    } @catch (NSException *e) {
      (void)e;   /* from a handler, if the run loop lets it through */
    }
    [pool release];
  }
  return *answers == n;
}

/* Asks for a snapshot; *answers counts its answers, and *shows is what
 * it shows. */
static void snap_ask(_TestActivityView *v, _TestActivityBackend *b, int *answers, int *shows)
{
  [v takeSnapshotWithConfiguration:nil
                 completionHandler:^(NSImage *image, NSError *error) {
    (void)image; (void)error;   /* the test's backend has no pixels */
    (*answers)++;
    *shows = b->taken;
  }];
}

static void test_WKWebView_overlapping_snapshots(void)
{
  fprintf(stderr, "[test_WKWebView_overlapping_snapshots]\n");
  /* Static, because an answer that comes after all writes to them. */
  static int first, second, shows1, shows2, never;
  static BOOL inside;
  _TestActivityView *v = [_TestActivityView alloc];   /* deliberately leaked: never initialised */
  _TestActivityBackend *b = [_TestActivityBackend new];
  b->told = [NSMutableArray new];
  object_setIvar(v, class_getInstanceVariable([WKWebView class], "_backend"), b);
  _TestActivityWindow *w = [_TestActivityWindow new];
#define HIDDEN_AGAIN() \
    snap_wait(v, &never, 1, 0.1); \
    EXPECT([[b->told lastObject] hasPrefix:@"-"], "the page is hidden again")

  /* The page changes late in the first one's second. */
  b->page = 1;
  snap_paint(v, b);
  snap_ask(v, b, &first, &shows1);
  snap_wait(v, &never, 1, 0.9);
  b->page = 2;
  snap_ask(v, b, &second, &shows2);
  EXPECT(snap_wait(v, &first, 1, 5) && shows1 == 1,
          "a page that sends no frame: answered all the same");
  snap_paint(v, b);
  EXPECT(snap_wait(v, &second, 1, 5) && shows2 == 2,
          "a snapshot asked for just before that shows the page as it was when asked");
  HIDDEN_AGAIN();

  /* One frame readies two, and the first's handler waits for the second. */
  first = second = 0;
  [v takeSnapshotWithConfiguration:nil
                 completionHandler:^(NSImage *image, NSError *error) {
    (void)image; (void)error;
    first++;
    inside = snap_wait(v, &second, 1, 3);
  }];
  snap_ask(v, b, &second, &shows2);
  snap_paint(v, b);
  snap_wait(v, &first, 1, 5);
  EXPECT(inside, "a handler can wait for the snapshot asked for after its own");
  snap_wait(v, &second, 1, 5);
  snap_wait(v, &never, 1, 0.2);
  EXPECT(first == 1 && second == 1, "and each is answered once");
  HIDDEN_AGAIN();

  /* The same, but the first's handler raises. */
  first = second = 0;
  [v takeSnapshotWithConfiguration:nil
                 completionHandler:^(NSImage *image, NSError *error) {
    (void)image; (void)error;
    first++;
    [NSException raise:@"WKTest" format:@"raised by a snapshot handler, on purpose"];
  }];
  snap_ask(v, b, &second, &shows2);
  snap_paint(v, b);
  snap_wait(v, &second, 1, 3);
  snap_wait(v, &never, 1, 0.2);
  EXPECT(first == 1 && second == 1, "a handler that raises doesn't cost the next its answer");
  HIDDEN_AGAIN();

  /* On screen and settled, though one asked for before is still waiting. */
  first = second = 0;
  v->testWindow = w;
  w->visible = YES;
  [v _updateActivity];
  snap_paint(v, b);
  snap_wait(v, &never, 1, 0.05);
  snap_ask(v, b, &first, &shows1);
  snap_wait(v, &never, 1, 0.4);
  snap_ask(v, b, &second, &shows2);
  EXPECT(second == 1, "on screen and settled: answered at once, whatever else waits");
  EXPECT(snap_wait(v, &first, 1, 5), "and the one that waited is answered too");
#undef HIDDEN_AGAIN
}

int main(int argc, const char *argv[])
{
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];

  /* First: it checks that nothing has started the GLib pump yet. */
  test_WKContentRuleListStore_compileWithoutView();

  /* Existing tests */
  test_WKWebViewConfiguration_defaults();
  test_WKWebViewConfiguration_copy();
  test_WKBackForwardList_appends();
  test_WKUserContentController_scripts();
  test_WKUserContentController_handlers();
  test_WKUserScript_copy();
  test_WKFindConfiguration_defaults();
  test_WKContentWorld_singletons();
  test_WKWebViewConfiguration_schemeHandlers();

  /* New value-type coverage */
  test_WKBackForwardList_itemAtIndex();
  test_WKBackForwardList_setCurrentIndex();
  test_WKBackForwardListItem();
  test_WKPreferences_defaults();
  test_WKPreferences_mutations();
  test_WKWebsiteDataStore();
  test_WKWebsiteDataStore_clear_withoutTypes();
  test_WKWebsiteDataStore_cookieStore();
  test_WKWebsiteDataStore_ephemeralSession();
  test_WKWebsiteDataStore_clear_cookies();
  test_WKProcessPool();
  test_WKSecurityOrigin();
  test_WKFrameInfo();
  test_WKNavigation();
  test_WKNavigationAction();
  test_WKNavigationResponse();
  test_WKScriptMessage();
  test_WKError_domain();
  test_WKSnapshotConfiguration_copy();
  test_WKPDFConfiguration_copy();
  test_WKFindConfiguration_copy();
  test_WKFindResult();
  test_WKWebView_findSelectorNames();
  test_WKWebView_downloadResponseMatching();
  test_WKUserScript_defaults();
  test_WKContentWorld_defaultClient();
  test_WKUserContentController_ruleList();
  test_WKUserContentController_ruleListChanges();
  test_WKWebView_navigationPolicy();
  test_WKWebView_textInputClient();
  test_WKWebView_tabLateAnswers();
  test_WKWebView_activity();
  test_WKWebView_overlapping_snapshots();
  test_WKContentRuleListStore();
  test_WKWebpagePreferences();
  test_WKDownload();
  test_WKWebViewConfiguration_processPool_swap();
  test_WKWebViewConfiguration_websiteDataStore_swap();
  test_weakMode_agrees();
  test_WKWebView_weakDelegates();
  test_webView_backPointers();
  test_WKDownload_webView();
  test_find_completionLifetime();

  fprintf(stderr, "\n==== %d passed, %d failed ====\n", g_pass, g_fail);
  [pool release];
  return (g_fail == 0) ? 0 : 1;
}
