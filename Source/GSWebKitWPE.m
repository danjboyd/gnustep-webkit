/* GSWebKitWPE.m
 *
 * WPE WebKit backend.  Bridges:
 *   - WebKitWebView (UI process API in libWPEWebKit)
 *   - wpe_view_backend_exportable_fdo (libWPEBackend-fdo) for rendering
 *     and input.
 *   - GLib main context, pumped from the AppKit run loop via NSTimer.
 *
 * Threading model
 * ---------------
 * Everything in this file is intended to run on the AppKit main
 * thread.  The GLib main context is driven by -pumpGLib: which is
 * installed as an NSTimer firing about 60 times per second.  All WPE
 * and WebKit callbacks therefore fire on the main thread, and we can
 * call into our host (WKWebView) without thread hops.
 *
 * Rendering pipeline
 * ------------------
 * WPE WebKit hands us pixel data via the SHM exportable backend.  On
 * each frame:
 *   1. export_shm_buffer is invoked with a wl_shm_buffer.
 *   2. We copy the pixels into a fresh NSBitmapImageRep, swizzling
 *      from BGRA (wl_shm ARGB8888 little-endian) to RGBA (what
 *      NSBitmapImageRep expects without the alpha-first flag).
 *   3. We release the buffer back to WPE and notify our host so that
 *      it can call setNeedsDisplay: on the AppKit side.
 *   4. dispatch_frame_complete is called so WPE will produce the next
 *      frame.
 *
 * Copyright (C) 2026 Free Software Foundation, Inc.
 *
 * This library is free software; you can redistribute it and/or modify
 * it under the terms of the GNU Lesser General Public License as
 * published by the Free Software Foundation; either version 2 of the
 * License, or (at your option) any later version.
 */

#import "GSWebKitWPE.h"
#import <WebKit/WebKitErrors.h>
#import "GSWebKitBackend.h"
#import "GSWebKitInternal.h"
#import <WebKit/WKWebViewConfiguration.h>
#import <WebKit/WKPreferences.h>
#import <WebKit/WKWebpagePreferences.h>
#import <WebKit/WKError.h>
#import <WebKit/WKNavigationAction.h>

#import <WebKit/WKNavigationDelegate.h>

#include <stdint.h>
#include <string.h>

#include <glib.h>
#include <gio/gio.h>

#include <wpe/wpe.h>
#include <wpe/fdo.h>
#include <wpe/unstable/fdo-shm.h>

#include <wpe/webkit.h>
#include <wayland-server.h>

/* ----------------------------------------------------------------------
 * Forward declarations of static C callbacks (they all trampoline into
 * methods on GSWebKitWPE via the user_data pointer).
 * -------------------------------------------------------------------- */

static void GSWPE_OnExportShmBuffer(void *data, struct wpe_fdo_shm_exported_buffer *buf);

/* WebKit's view owns the exportable backend, and may outlive -shutdown
 * (until WebKit lets go of it), so its frames reach the backend through
 * this link, which -shutdown cuts. */
struct GSWPE_ExportLink {
  GSWebKitWPE *owner;   /* unretained; NULL after -shutdown */
  struct wpe_view_backend_exportable_fdo *exportable;
};
static void GSWPE_ExportLinkFree(void *data);

/* Custom URL schemes are registered on WebKit's web context, which views
 * share (all use the default context today), and only once each.  So each
 * scheme is registered once per context, and a request goes to the
 * handler of the view that made it.
 *
 * Threads: all of this, -shutdown, and the frame callbacks run on the
 * main thread, from GLib's default main context, which the GLib pump
 * drives there.  WebKit calls nothing on other threads. */
static GHashTable *GSWPE_schemesRegistered;  /* "<context>:<scheme>" -> itself */
static GHashTable *GSWPE_backendsByView;     /* WebKitWebView * -> GSWebKitWPE *, unretained */
static void GSWPE_OnSchemeRequest(WebKitURISchemeRequest *request, gpointer unused);
static void GSWPE_OnLoadChanged(WebKitWebView *view, WebKitLoadEvent ev, gpointer ud);
static gboolean GSWPE_OnLoadFailed(WebKitWebView *view, WebKitLoadEvent ev,
                                   const gchar *uri, GError *err, gpointer ud);
static void GSWPE_OnNotifyTitle(GObject *src, GParamSpec *spec, gpointer ud);
static void GSWPE_OnNotifyURI(GObject *src, GParamSpec *spec, gpointer ud);
static void GSWPE_OnNotifyProgress(GObject *src, GParamSpec *spec, gpointer ud);
static void GSWPE_OnNotifyIsLoading(GObject *src, GParamSpec *spec, gpointer ud);
static gboolean GSWPE_OnScriptDialog(WebKitWebView *view,
                                     WebKitScriptDialog *dialog, gpointer ud);
static void GSWPE_OnMouseTargetChanged(WebKitWebView *view,
                                       WebKitHitTestResult *hit,
                                       guint modifiers,
                                       gpointer ud);
static gboolean GSWPE_OnRunFileChooser(WebKitWebView *view,
                                       WebKitFileChooserRequest *request,
                                       gpointer ud);
static void     GSWPE_OnDownloadStarted(GObject *source,
                                        WebKitDownload *download,
                                        gpointer ud);
static NSURLResponse *GSWPE_CopyResponse(WebKitURIResponse *r);
static void GSWPE_OnScriptMessageReceived(WebKitUserContentManager *mgr,
                                          JSCValue *value, gpointer ud);
/* Every permission a page asks for (camera, microphone, screen,
 * location, notifications, storage access, DRM, ...) is refused.
 * The wrapper has no API for granting them yet, and refusing
 * explicitly keeps that true whatever WebKit's own default is. */
static gboolean GSWPE_OnPermissionRequest(WebKitWebView *view,
                                          WebKitPermissionRequest *request,
                                          gpointer ud)
{
  (void)view; (void)ud;
  webkit_permission_request_deny(request);
  return TRUE;
}

static gboolean GSWPE_OnDecidePolicy(WebKitWebView *view,
                                     WebKitPolicyDecision *decision,
                                     WebKitPolicyDecisionType type,
                                     gpointer ud);
static void GSWPE_OnEvaluateJavaScriptFinished(GObject *source,
                                               GAsyncResult *result, gpointer ud);

/* Per-message-handler context attached to its signal closure as user
 * data so the callback can recover both the backend and the
 * registered name without external bookkeeping. */
struct GSWPE_HandlerCtx {
  GSWebKitWPE *backend;   /* weak: backend owns the registration */
  gchar       *name;      /* g_strdup'd UTF-8 */
};

static void GSWPE_HandlerCtxFree(gpointer data, GClosure *closure);

/* Convert a JSCValue produced by a finished evaluate_javascript call
 * into an Objective-C object using the same rules WKWebView documents
 * (string -> NSString, number -> NSNumber, etc.).  Returns nil and
 * fills *outError if the value is of an unsupported type. */
static id GSWPE_ConvertJSCValue(JSCValue *value, NSError **outError);


/* ----------------------------------------------------------------------
 * One-time global initialisation.
 * -------------------------------------------------------------------- */

static gboolean GSWPE_globalsInitialized = FALSE;

static void GSWPE_InitializeGlobals(void)
{
  if (GSWPE_globalsInitialized) {
    return;
  }
  /* Load the FDO backend shared library so libwpe can locate it. */
  wpe_loader_init("libWPEBackend-fdo-1.0.so");
  /* SHM path: CPU-side pixel buffers, no EGL/dma-buf required. */
  wpe_fdo_initialize_shm();
  GSWPE_globalsInitialized = TRUE;
}


/* ----------------------------------------------------------------------
 * Pending JavaScript-evaluation contexts.
 *
 * GAsync callbacks need to carry an Objective-C completion block; we
 * heap-allocate a small struct that owns a Block_copy of the block and
 * a back pointer to the owning backend.
 * -------------------------------------------------------------------- */

typedef void (^GSWPE_JSCompletion)(id result, NSError *error);

struct GSWPE_PendingEval {
  GSWPE_JSCompletion block;   /* retained via Block_copy */
};


/* ----------------------------------------------------------------------
 * GSWebKitWPE
 * -------------------------------------------------------------------- */

@interface _GSWPEFindRequest : NSObject
{
@public
  NSString *text;
  guint32   opts;
  void    (^block)(BOOL);
}
@end

@implementation _GSWPEFindRequest
- (void)dealloc
{
  [text release];
  if (block) Block_release(block);
  [super dealloc];
}
@end

@interface GSWebKitWPE (GSWPEFind)
- (void)_findFinished:(BOOL)found;
@end

static void GSWPE_OnFindFound(WebKitFindController *fc, guint count, gpointer ud)
{
  (void)fc; (void)count;
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  [(GSWebKitWPE *)ud _findFinished:YES];
  [pool release];
}

static void GSWPE_OnFindFailed(WebKitFindController *fc, gpointer ud)
{
  (void)fc;
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  [(GSWebKitWPE *)ud _findFinished:NO];
  [pool release];
}

/* ------------------------------------------------------------------ */
/* Input method context.  WebKit asks this object for the composition
 * (preedit) text and listens to its signals; WKWebView's
 * NSTextInputClient methods feed it.  It filters no key events: the
 * GNUstep input server has already done that before -keyDown:. */

typedef struct _GSWKIMContext {
  WebKitInputMethodContext parent_instance;
  gchar *preedit;          /* UTF-8, never NULL */
  guint  cursor;           /* in characters */
  int    caret_x, caret_y, caret_w, caret_h;
} GSWKIMContext;

typedef struct _GSWKIMContextClass {
  WebKitInputMethodContextClass parent_class;
} GSWKIMContextClass;

G_DEFINE_TYPE(GSWKIMContext, gswk_im_context, WEBKIT_TYPE_INPUT_METHOD_CONTEXT)

static void gswk_im_get_preedit(WebKitInputMethodContext *ctx, gchar **text,
                                GList **underlines, guint *cursor_offset)
{
  GSWKIMContext *im = (GSWKIMContext *)ctx;
  if (text) *text = g_strdup(im->preedit);
  if (underlines) {
    *underlines = NULL;
    glong n = g_utf8_strlen(im->preedit, -1);
    if (n > 0)
      *underlines = g_list_prepend(NULL, webkit_input_method_underline_new(0, (guint)n));
  }
  if (cursor_offset) *cursor_offset = im->cursor;
}

static gboolean gswk_im_filter_key_event(WebKitInputMethodContext *ctx, gpointer ev)
{
  (void)ctx; (void)ev;
  return FALSE;
}

static void gswk_im_notify_cursor_area(WebKitInputMethodContext *ctx,
                                       int x, int y, int w, int h)
{
  GSWKIMContext *im = (GSWKIMContext *)ctx;
  im->caret_x = x; im->caret_y = y; im->caret_w = w; im->caret_h = h;
}

static void gswk_im_set_preedit(GSWKIMContext *im, const char *utf8, guint cursor)
{
  gboolean was = (im->preedit[0] != '\0');
  gboolean now = (utf8 != NULL && utf8[0] != '\0');
  if (!was && !now) return;
  if (!was) g_signal_emit_by_name(im, "preedit-started");
  g_free(im->preedit);
  im->preedit = g_strdup(now ? utf8 : "");
  im->cursor  = now ? cursor : 0;
  g_signal_emit_by_name(im, "preedit-changed");
  if (!now) g_signal_emit_by_name(im, "preedit-finished");
}

static void gswk_im_reset(WebKitInputMethodContext *ctx)
{
  /* WebKit dropped the composition (focus moved, the page reset the
   * field): forget it without committing. */
  gswk_im_set_preedit((GSWKIMContext *)ctx, "", 0);
}

static void gswk_im_finalize(GObject *obj)
{
  g_free(((GSWKIMContext *)obj)->preedit);
  G_OBJECT_CLASS(gswk_im_context_parent_class)->finalize(obj);
}

static void gswk_im_context_class_init(GSWKIMContextClass *klass)
{
  WebKitInputMethodContextClass *ic = WEBKIT_INPUT_METHOD_CONTEXT_CLASS(klass);
  ic->get_preedit        = gswk_im_get_preedit;
  ic->filter_key_event   = gswk_im_filter_key_event;
  ic->notify_cursor_area = gswk_im_notify_cursor_area;
  ic->reset              = gswk_im_reset;
  G_OBJECT_CLASS(klass)->finalize = gswk_im_finalize;
}

static void gswk_im_context_init(GSWKIMContext *im)
{
  im->preedit = g_strdup("");
}

/* One running download: the WebKitDownload, its signals and the
 * WKDownload the app sees.  The backend keeps it until it ends. */
@interface _GSWPEDownload : NSObject <GSWebKitEngineDownload>
{
  WebKitDownload *_download;      /* ref'd; NULL once ended */
  GSWebKitWPE    *_backend;       /* not retained; nil once ended */
  WKDownload     *_public;
  NSError        *_error;
  NSMutableArray *_cancelBlocks;
  BOOL            _cancelled;
}
- (instancetype)initWithDownload:(WebKitDownload *)download backend:(GSWebKitWPE *)backend;
- (WKDownload *)publicDownload;
- (void)abandon;
- (void)decideDestination:(const gchar *)suggested;
- (void)receivedData;
- (void)failed:(GError *)err;
- (void)finished;
@end

@interface GSWebKitWPE ()
- (void)_downloadStarted:(WebKitDownload *)download;
- (void)_downloadEnded:(_GSWPEDownload *)d;
- (void)deliverFrameFromShmBuffer:(struct wpe_fdo_shm_exported_buffer *)buf;
- (void)handleScriptDialog:(WebKitScriptDialog *)dialog;
- (void)installInitialSettingsFrom:(WKWebViewConfiguration *)config;
@end


@implementation GSWebKitWPE
{
  /* Engine objects (raw glib/webkit pointers, manually g_object_unref'd
   * in -shutdown / -dealloc). */
  WebKitWebView            *_view;
  WebKitWebViewBackend     *_viewBackend;
  WebKitUserContentManager *_userContent;
  WebKitSettings           *_settings;
  WebKitNetworkSession     *_netSession;   /* ref'd: the configuration's data store's session */

  /* WPE rendering. */
  struct wpe_view_backend_exportable_fdo *_exportable;  /* owned by _view, via _exportLink */
  struct GSWPE_ExportLink *_exportLink;
  BOOL                                    _activityTold;  /* libwpe knows WebKit's initial state */
  uint32_t                                _width;
  uint32_t                                _height;

  /* Pixel buffer state.  _frameLock protects the latest-frame ivars
   * because, while WPE callbacks land on the main thread today, the
   * AppKit -drawRect: can be reached from the same thread on a
   * different call stack and we want to keep frame swaps atomic. */
  NSLock                   *_frameLock;
  NSBitmapImageRep         *_currentFrame;
  NSSize                    _currentFrameSize;


  /* Tracked signal handler ids so we can disconnect cleanly. */
  gulong                    _signalLoadChanged;
  gulong                    _signalLoadFailed;
  gulong                    _signalNotifyTitle;
  gulong                    _signalNotifyURI;
  gulong                    _signalNotifyProgress;
  gulong                    _signalNotifyIsLoading;
  gulong                    _signalScriptDialog;
  gulong                    _signalMouseTarget;
  gulong                    _signalRunFileChooser;
  gulong                    _signalDownloadStarted;
  gulong                    _signalDecidePolicy;
  gulong                    _signalPermissionRequest;
  GSWKIMContext            *_imContext;          /* owned */
  NSMutableArray           *_downloads;          /* _GSWPEDownload, running */

  NSMutableDictionary      *_handlerSignalIds;   /* name -> NSNumber(gulong) */

  NSDictionary             *_schemeHandlers;     /* scheme -> handler, from the configuration */

  /* Find in page: one search runs at a time.  WebKit's find
   * controller answers with untagged signals, so overlapping searches
   * would hand one search's answer to another's caller. */
  NSMutableArray           *_findQueue;          /* _GSWPEFindRequest, waiting */
  id                        _findActive;         /* _GSWPEFindRequest, running */
  gulong                    _findSidFound;
  gulong                    _findSidFailed;

  /* Cached state we want to expose synchronously. */
  NSString                 *_customUserAgent;
}

- (instancetype)initWithConfiguration:(WKWebViewConfiguration *)config
{
  self = [super init];
  if (self == nil) {
    return nil;
  }

  GSWPE_InitializeGlobals();

  _frameLock = [[NSLock alloc] init];
  _handlerSignalIds = [[NSMutableDictionary alloc] init];
  _width  = 800;
  _height = 600;

  /* Construct the WPE FDO exportable view backend. */
  static const struct wpe_view_backend_exportable_fdo_client client = {
      .export_buffer_resource = NULL,
      .export_dmabuf_resource = NULL,
      .export_shm_buffer      = GSWPE_OnExportShmBuffer,
      ._wpe_reserved0         = NULL,
      ._wpe_reserved1         = NULL,
  };
  _exportLink = g_new0(struct GSWPE_ExportLink, 1);
  _exportLink->owner = self;
  _exportable = wpe_view_backend_exportable_fdo_create(&client, _exportLink,
                                                       _width, _height);
  _exportLink->exportable = _exportable;
  if (_exportable == NULL) {
    g_free(_exportLink);
    _exportLink = NULL;
    NSLog(@"GSWebKitWPE: wpe_view_backend_exportable_fdo_create failed");
    [self release];
    return nil;
  }

  struct wpe_view_backend *backend =
      wpe_view_backend_exportable_fdo_get_view_backend(_exportable);

  _viewBackend = webkit_web_view_backend_new(backend, GSWPE_ExportLinkFree,
                                             _exportLink);
  /* The network session is construct-only: a non-persistent data store
   * gets its own ephemeral session, so nothing it loads is written to
   * disk.  Without this every view shared the persistent default. */
  _netSession = (WebKitNetworkSession *)[[config websiteDataStore] _networkSession];
  if (_netSession == NULL) {
    _netSession = webkit_network_session_get_default();
  }
  if (_netSession != NULL) {
    g_object_ref(_netSession);
  }
  /* Not floating: g_object_new's reference is ours, released in -shutdown.
   * (Sinking it as well kept every view, and its web process, alive.) */
  _view = (WebKitWebView *)g_object_new(WEBKIT_TYPE_WEB_VIEW,
                                        "backend", _viewBackend,
                                        "network-session", _netSession,
                                        NULL);

  _settings    = webkit_web_view_get_settings(_view);          /* unowned */
  _userContent = webkit_web_view_get_user_content_manager(_view); /* unowned */

  _imContext = g_object_new(gswk_im_context_get_type(), NULL);
  webkit_web_view_set_input_method_context(_view, WEBKIT_INPUT_METHOD_CONTEXT(_imContext));

  [self installInitialSettingsFrom:config];
  [self installSchemeHandlersFrom:config];
  [self installContentFiltersFrom:config];

  /* Connect signals.  GSWPE_ self-pointer goes through the user_data
   * channel; the callbacks trampoline back into Objective-C land. */
  _signalLoadChanged = g_signal_connect(_view, "load-changed",
                                        G_CALLBACK(GSWPE_OnLoadChanged), self);
  _signalLoadFailed  = g_signal_connect(_view, "load-failed",
                                        G_CALLBACK(GSWPE_OnLoadFailed), self);
  _signalNotifyTitle = g_signal_connect(_view, "notify::title",
                                        G_CALLBACK(GSWPE_OnNotifyTitle), self);
  _signalNotifyURI   = g_signal_connect(_view, "notify::uri",
                                        G_CALLBACK(GSWPE_OnNotifyURI), self);
  _signalNotifyProgress = g_signal_connect(_view, "notify::estimated-load-progress",
                                           G_CALLBACK(GSWPE_OnNotifyProgress), self);
  _signalNotifyIsLoading = g_signal_connect(_view, "notify::is-loading",
                                            G_CALLBACK(GSWPE_OnNotifyIsLoading), self);
  _signalScriptDialog = g_signal_connect(_view, "script-dialog",
                                         G_CALLBACK(GSWPE_OnScriptDialog), self);
  _signalMouseTarget = g_signal_connect(_view, "mouse-target-changed",
                                        G_CALLBACK(GSWPE_OnMouseTargetChanged), self);
  _signalRunFileChooser = g_signal_connect(_view, "run-file-chooser",
                                           G_CALLBACK(GSWPE_OnRunFileChooser), self);
  _signalDecidePolicy = g_signal_connect(_view, "decide-policy",
                                         G_CALLBACK(GSWPE_OnDecidePolicy), self);
  _signalPermissionRequest = g_signal_connect(_view, "permission-request",
                                              G_CALLBACK(GSWPE_OnPermissionRequest), self);

  /* In WPE 2.x the download-started signal lives on
   * WebKitNetworkSession, not WebKitWebContext (where it was in older
   * versions).  Connect to this view's session. */
  if (_netSession != NULL) {
    _signalDownloadStarted = g_signal_connect(_netSession, "download-started",
                                              G_CALLBACK(GSWPE_OnDownloadStarted), self);
  }

  /* WebKit's signals and IPC run on GLib's default main context: make
   * sure the shared pump is driving it. */
  GSWebKitEnsureGLibPump();

  return self;
}

- (void)installSchemeHandlersFrom:(WKWebViewConfiguration *)config
{
  NSDictionary *handlers = [config _schemeHandlers];
  if ([handlers count] == 0) return;
  WebKitWebContext *ctx = webkit_web_view_get_context(_view);
  if (ctx == NULL) return;
  _schemeHandlers = [handlers copy];
  if (GSWPE_backendsByView == NULL) {
    GSWPE_backendsByView = g_hash_table_new(g_direct_hash, g_direct_equal);
    GSWPE_schemesRegistered = g_hash_table_new_full(g_str_hash, g_str_equal,
                                                    g_free, NULL);
  }
  g_hash_table_insert(GSWPE_backendsByView, _view, self);
  NSEnumerator *e = [_schemeHandlers keyEnumerator];
  NSString *scheme;
  while ((scheme = [e nextObject]) != nil) {
    const char *name = [scheme UTF8String];
    char *key = g_strdup_printf("%p:%s", (void *)ctx, name);
    if (g_hash_table_contains(GSWPE_schemesRegistered, key)) {
      g_free(key);
      continue;
    }
    g_hash_table_insert(GSWPE_schemesRegistered, key, key);
    webkit_web_context_register_uri_scheme(ctx, name,
        GSWPE_OnSchemeRequest, NULL, NULL);
  }
}

/* The handler for a request from this view, retained and autoreleased,
 * or nil. */
- (id)_schemeHandlerForScheme:(NSString *)scheme
{
  return [[[_schemeHandlers objectForKey:[scheme lowercaseString]] retain] autorelease];
}

- (void)installContentFiltersFrom:(WKWebViewConfiguration *)config
{
  [self setContentRuleLists:[[config userContentController] _ruleLists]];
}

- (void)setContentRuleLists:(NSArray *)ruleLists
{
  if (_userContent == NULL) return;
  /* Replace, not merge: the controller's list is the whole truth, so a
   * list removed there stops blocking here (e.g. Mail's Load images). */
  webkit_user_content_manager_remove_all_filters(_userContent);
  NSEnumerator *e = [ruleLists objectEnumerator];
  WKContentRuleList *rl;
  while ((rl = [e nextObject]) != nil) {
    WebKitUserContentFilter *f = (WebKitUserContentFilter *)[rl _filter];
    if (f != NULL) {
      webkit_user_content_manager_add_filter(_userContent, f);
    }
  }
}

- (void)setDrawsBackground:(BOOL)drawsBackground
{
  if (_view == NULL) return;
  /* Alpha 0 leaves pixels the page does not paint transparent in the
   * exported ARGB buffer; WKWebView then composites over its superview. */
  WebKitColor c = { 1.0, 1.0, 1.0, drawsBackground ? 1.0 : 0.0 };
  webkit_web_view_set_background_color(_view, &c);
}

- (void)installInitialSettingsFrom:(WKWebViewConfiguration *)config
{
  if (_settings == NULL) {
    return;
  }
  /* The page's own scripts (markup: <script>, on* attributes,
   * javascript: URLs) are off when defaultWebpagePreferences says so;
   * JavaScript the app runs (evaluateJavaScript:, user scripts) is not
   * affected.  WKPreferences.javaScriptEnabled below turns off both. */
  /* For tests only: fake cameras and microphones, so a test can show
   * that a page asking for them is refused. */
  {
    const char *mock = getenv("GSWEBKIT_MOCK_CAPTURE_DEVICES");
    if (mock != NULL && strcmp(mock, "1") == 0)
      webkit_settings_set_enable_mock_capture_devices(_settings, TRUE);
  }
  WKWebpagePreferences *pagePrefs = [config defaultWebpagePreferences];
  webkit_settings_set_enable_javascript_markup(_settings,
      (pagePrefs == nil || [pagePrefs allowsContentJavaScript]) ? TRUE : FALSE);
  WKPreferences *prefs = [config preferences];
  if (prefs != nil) {
    webkit_settings_set_enable_javascript(_settings,
                                          [prefs javaScriptEnabled] ? TRUE : FALSE);
    webkit_settings_set_javascript_can_open_windows_automatically(
        _settings, [prefs javaScriptCanOpenWindowsAutomatically] ? TRUE : FALSE);
    if ([prefs minimumFontSize] > 0.0) {
      webkit_settings_set_minimum_font_size(_settings,
                                            (guint32)[prefs minimumFontSize]);
    }
  }

  NSString *uaSuffix = [config applicationNameForUserAgent];
  if ([uaSuffix length] > 0) {
    webkit_settings_set_user_agent_with_application_details(
        _settings, [uaSuffix UTF8String], NULL);
  }
}

- (void)dealloc
{
  [self shutdown];
  [_frameLock release];
  [_handlerSignalIds release];
  [_findQueue release];
  [_downloads release];
  [_currentFrame release];
  [_customUserAgent release];
  [super dealloc];
}

- (void)_downloadStarted:(WebKitDownload *)download
{
  /* The session belongs to every view that shares the data store. */
  if (_view == NULL || webkit_download_get_web_view(download) != _view) return;
  if (_downloads == nil) _downloads = [[NSMutableArray alloc] init];
  _GSWPEDownload *d = [[[_GSWPEDownload alloc] initWithDownload:download
                                                        backend:self] autorelease];
  [_downloads addObject:d];
  id <GSWebKitBackendHost> host = [self host];
  if ([host respondsToSelector:@selector(backend:didStartDownload:)]) {
    [host backend:self didStartDownload:[d publicDownload]];
  }
}

- (void)_downloadEnded:(_GSWPEDownload *)d
{
  [_downloads removeObjectIdenticalTo:d];
}

- (void)setVisible:(BOOL)visible
          inWindow:(BOOL)inWindow
           focused:(BOOL)focused
{
  if (_exportable == NULL) return;
  struct wpe_view_backend *backend =
      wpe_view_backend_exportable_fdo_get_view_backend(_exportable);
  const uint32_t all = wpe_view_activity_state_visible
      | wpe_view_activity_state_focused | wpe_view_activity_state_in_window;
  uint32_t on = (visible  ? wpe_view_activity_state_visible   : 0)
              | (inWindow ? wpe_view_activity_state_in_window : 0)
              | (focused  ? wpe_view_activity_state_focused   : 0);
  if (!_activityTold) {
    /* WebKit starts with every state on but libwpe with none, and libwpe
     * passes on only what changes: turning a state off would be lost.
     * Begin where WebKit is. */
    wpe_view_backend_add_activity_state(backend, all);
    _activityTold = YES;
  }
  wpe_view_backend_add_activity_state(backend, on);
  wpe_view_backend_remove_activity_state(backend, all & ~on);
}

- (void)shutdown
{
  NSArray *downloads = [NSArray arrayWithArray:_downloads];
  [_downloads removeAllObjects];
  [downloads makeObjectsPerformSelector:@selector(abandon)];

  if (_view != NULL && _findSidFound != 0) {
    WebKitFindController *fc = webkit_web_view_get_find_controller(_view);
    if (fc != NULL) {
      g_signal_handler_disconnect(fc, _findSidFound);
      g_signal_handler_disconnect(fc, _findSidFailed);
    }
  }
  _findSidFound = _findSidFailed = 0;
  [self _failAllFinds];

  if (_view != NULL) {
    if (_signalLoadChanged)     g_signal_handler_disconnect(_view, _signalLoadChanged);
    if (_signalLoadFailed)      g_signal_handler_disconnect(_view, _signalLoadFailed);
    if (_signalNotifyTitle)     g_signal_handler_disconnect(_view, _signalNotifyTitle);
    if (_signalNotifyURI)       g_signal_handler_disconnect(_view, _signalNotifyURI);
    if (_signalNotifyProgress)  g_signal_handler_disconnect(_view, _signalNotifyProgress);
    if (_signalNotifyIsLoading) g_signal_handler_disconnect(_view, _signalNotifyIsLoading);
    if (_signalScriptDialog)    g_signal_handler_disconnect(_view, _signalScriptDialog);
    if (_signalMouseTarget)     g_signal_handler_disconnect(_view, _signalMouseTarget);
    if (_signalRunFileChooser)  g_signal_handler_disconnect(_view, _signalRunFileChooser);
    if (_signalDecidePolicy)    g_signal_handler_disconnect(_view, _signalDecidePolicy);
    if (_signalPermissionRequest) g_signal_handler_disconnect(_view, _signalPermissionRequest);
    if (_signalDownloadStarted) {
      if (_netSession != NULL) {
        g_signal_handler_disconnect(_netSession, _signalDownloadStarted);
      }
      _signalDownloadStarted = 0;
    }
  }
  _signalLoadChanged = _signalLoadFailed = 0;
  _signalDecidePolicy = _signalPermissionRequest = 0;
  _signalNotifyTitle = _signalNotifyURI = 0;
  _signalNotifyProgress = _signalNotifyIsLoading = _signalScriptDialog = 0;
  _signalMouseTarget = _signalRunFileChooser = 0;

  if (_userContent != NULL && _handlerSignalIds != nil) {
    NSEnumerator *e = [_handlerSignalIds keyEnumerator];
    NSString *name;
    while ((name = [e nextObject]) != nil) {
      NSNumber *sid = [_handlerSignalIds objectForKey:name];
      g_signal_handler_disconnect(_userContent, (gulong)[sid unsignedLongValue]);
      webkit_user_content_manager_unregister_script_message_handler(
          _userContent, [name UTF8String], NULL);
    }
    [_handlerSignalIds removeAllObjects];
  }

  if (_view != NULL && GSWPE_backendsByView != NULL) {
    g_hash_table_remove(GSWPE_backendsByView, _view);
  }
  [_schemeHandlers release];
  _schemeHandlers = nil;

  /* Frames that come from now on are dropped.  The link is cut, and the
   * view taken out of the scheme registry, before the view is released:
   * WebKit may keep it, and call back, for a while after. */
  if (_exportLink != NULL) {
    _exportLink->owner = nil;
    _exportLink = NULL;
  }
  _exportable = NULL;   /* freed with the view, by GSWPE_ExportLinkFree */
  if (_view != NULL) {
    g_object_unref(_view);
    _view = NULL;
  }
  if (_imContext != NULL) {
    g_object_unref(_imContext);
    _imContext = NULL;
  }
  if (_netSession != NULL) {
    g_object_unref(_netSession);
    _netSession = NULL;
  }
  _settings    = NULL;  /* owned by view */
  _userContent = NULL;  /* owned by view */

  if (_viewBackend != NULL) {
    /* webkit_web_view_backend is owned by the WebKitWebView; do not
     * unref here.  It's freed when the view is finalised. */
    _viewBackend = NULL;
  }
}


/* ------------------------------------------------------------------ */
#pragma mark Sizing

- (void)setSize:(NSSize)size scale:(CGFloat)scale
{
  uint32_t w = (uint32_t)MAX(1.0, size.width  * scale);
  uint32_t h = (uint32_t)MAX(1.0, size.height * scale);
  if (w == _width && h == _height) {
    return;
  }
  _width  = w;
  _height = h;
  if (_exportable != NULL) {
    struct wpe_view_backend *be =
        wpe_view_backend_exportable_fdo_get_view_backend(_exportable);
    wpe_view_backend_dispatch_set_size(be, _width, _height);
    if (scale > 0.0) {
      wpe_view_backend_dispatch_set_device_scale_factor(be, (float)scale);
    }
  }
}


/* ------------------------------------------------------------------ */
#pragma mark Navigation

- (void)loadURL:(NSURL *)url
{
  if (_view == NULL || url == nil) {
    return;
  }
  NSString *s = [url absoluteString];
  webkit_web_view_load_uri(_view, [s UTF8String]);
}

- (void)loadHTMLString:(NSString *)html baseURL:(NSURL *)baseURL
{
  if (_view == NULL || html == nil) {
    return;
  }
  const char *base = NULL;
  if (baseURL != nil) {
    base = [[baseURL absoluteString] UTF8String];
  }
  webkit_web_view_load_html(_view, [html UTF8String], base);
}

- (void)reload
{
  if (_view != NULL) webkit_web_view_reload(_view);
}

- (void)reloadFromOrigin
{
  if (_view != NULL) webkit_web_view_reload_bypass_cache(_view);
}

- (void)stopLoading
{
  if (_view != NULL) webkit_web_view_stop_loading(_view);
}

- (BOOL)canGoBack
{
  return (_view != NULL) ? (BOOL)webkit_web_view_can_go_back(_view) : NO;
}

- (BOOL)canGoForward
{
  return (_view != NULL) ? (BOOL)webkit_web_view_can_go_forward(_view) : NO;
}

- (void)goBack
{
  if (_view != NULL) webkit_web_view_go_back(_view);
}

- (void)goForward
{
  if (_view != NULL) webkit_web_view_go_forward(_view);
}


/* ------------------------------------------------------------------ */
#pragma mark Find in page

- (void)findString:(NSString *)text
        backwards:(BOOL)backwards
    caseSensitive:(BOOL)caseSensitive
            wraps:(BOOL)wraps
        completion:(void (^)(BOOL))completion
{
  if (_view == NULL || [text length] == 0) {
    if (completion) completion(NO);
    return;
  }
  guint32 opts = WEBKIT_FIND_OPTIONS_NONE;
  if (!caseSensitive) opts |= WEBKIT_FIND_OPTIONS_CASE_INSENSITIVE;
  if (backwards)      opts |= WEBKIT_FIND_OPTIONS_BACKWARDS;
  if (wraps)          opts |= WEBKIT_FIND_OPTIONS_WRAP_AROUND;

  _GSWPEFindRequest *req = [[[_GSWPEFindRequest alloc] init] autorelease];
  req->text  = [text copy];
  req->opts  = opts;
  req->block = completion ? Block_copy(completion) : NULL;
  if (_findQueue == nil) _findQueue = [[NSMutableArray alloc] init];
  [_findQueue addObject:req];
  if (_findActive == nil) [self _startNextFind];
}

- (void)_startNextFind
{
  if (_findActive != nil || [_findQueue count] == 0 || _view == NULL) return;
  _GSWPEFindRequest *req = [[_findQueue objectAtIndex:0] retain];
  [_findQueue removeObjectAtIndex:0];
  _findActive = req;   /* owns the retain */

  WebKitFindController *fc = webkit_web_view_get_find_controller(_view);
  if (fc == NULL) {
    [self _findFinished:NO];
    return;
  }
  if (_findSidFound == 0) {
    _findSidFound = g_signal_connect(fc, "found-text",
                                     G_CALLBACK(GSWPE_OnFindFound), self);
    _findSidFailed = g_signal_connect(fc, "failed-to-find-text",
                                      G_CALLBACK(GSWPE_OnFindFailed), self);
  }
  webkit_find_controller_search(fc, [req->text UTF8String], req->opts, G_MAXUINT);
}

- (void)_findFinished:(BOOL)found
{
  _GSWPEFindRequest *req = _findActive;
  if (req == nil) return;   /* an answer nobody is waiting for */
  _findActive = nil;
  if (req->block) req->block(found);
  [req release];
  [self _startNextFind];
}

/* Every waiting or running search answers NO; for shutdown. */
- (void)_failAllFinds
{
  NSArray *waiting = [[_findQueue copy] autorelease];
  [_findQueue removeAllObjects];
  if (_findActive != nil) {
    _GSWPEFindRequest *req = _findActive;
    _findActive = nil;
    if (req->block) req->block(NO);
    [req release];
  }
  NSEnumerator *e = [waiting objectEnumerator];
  _GSWPEFindRequest *req;
  while ((req = [e nextObject]) != nil) {
    if (req->block) req->block(NO);
  }
}


/* ------------------------------------------------------------------ */
#pragma mark Input method

static guint GSWPE_CharOffset(NSString *s, NSUInteger utf16)
{
  if (utf16 > [s length]) utf16 = [s length];
  return (guint)g_utf8_strlen([[s substringToIndex:utf16] UTF8String], -1);
}

- (void)setMarkedText:(NSString *)text cursor:(NSUInteger)cursor
{
  if (_imContext == NULL) return;
  gswk_im_set_preedit(_imContext, [text UTF8String], GSWPE_CharOffset(text, cursor));
}

- (void)commitText:(NSString *)text
{
  if (_imContext == NULL) return;
  /* As input methods do: commit (which ends WebKit's composition with
   * this text), then report the preedit gone. */
  gboolean composing = (_imContext->preedit[0] != '\0');
  if (composing) {
    g_free(_imContext->preedit);
    _imContext->preedit = g_strdup("");
    _imContext->cursor = 0;
  }
  if ([text length] > 0)
    g_signal_emit_by_name(_imContext, "committed", [text UTF8String]);
  if (composing) {
    g_signal_emit_by_name(_imContext, "preedit-changed");
    g_signal_emit_by_name(_imContext, "preedit-finished");
  }
}

- (NSString *)markedText
{
  if (_imContext == NULL) return @"";
  return [NSString stringWithUTF8String:_imContext->preedit];
}

- (NSRect)caretRect
{
  if (_imContext == NULL) return NSZeroRect;
  return NSMakeRect(_imContext->caret_x, _imContext->caret_y,
                    _imContext->caret_w, _imContext->caret_h);
}


/* ------------------------------------------------------------------ */
#pragma mark JavaScript

- (void)evaluateJavaScript:(NSString *)javaScript
                completion:(void (^)(id, NSError *))completion
{
  if (_view == NULL || javaScript == nil) {
    if (completion != NULL) completion(nil, nil);
    return;
  }
  struct GSWPE_PendingEval *pending = g_new0(struct GSWPE_PendingEval, 1);
  pending->block = (completion != NULL) ? Block_copy(completion) : NULL;

  webkit_web_view_evaluate_javascript(_view,
                                      [javaScript UTF8String],
                                      -1,         /* length, -1 = NUL-terminated */
                                      NULL,       /* world_name */
                                      NULL,       /* source_uri */
                                      NULL,       /* cancellable */
                                      GSWPE_OnEvaluateJavaScriptFinished,
                                      pending);
}


/* ------------------------------------------------------------------ */
#pragma mark User content

- (void)addUserScript:(NSString *)source
        injectionTime:(NSInteger)injectionTime
     forMainFrameOnly:(BOOL)mainFrameOnly
{
  if (_userContent == NULL || source == nil) {
    return;
  }
  WebKitUserContentInjectedFrames frames = mainFrameOnly
      ? WEBKIT_USER_CONTENT_INJECT_TOP_FRAME
      : WEBKIT_USER_CONTENT_INJECT_ALL_FRAMES;
  WebKitUserScriptInjectionTime time = (injectionTime == 0)
      ? WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_START
      : WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_END;
  WebKitUserScript *script = webkit_user_script_new([source UTF8String],
                                                    frames, time, NULL, NULL);
  webkit_user_content_manager_add_script(_userContent, script);
  webkit_user_script_unref(script);
}

- (void)registerScriptMessageHandlerName:(NSString *)name
{
  if (_userContent == NULL || [name length] == 0) {
    return;
  }
  if ([_handlerSignalIds objectForKey:name] != nil) {
    return;  /* already registered */
  }
  if (!webkit_user_content_manager_register_script_message_handler(
          _userContent, [name UTF8String], NULL)) {
    NSLog(@"GSWebKitWPE: failed to register script message handler '%@'", name);
    return;
  }
  NSString *detailed = [@"script-message-received::" stringByAppendingString:name];
  struct GSWPE_HandlerCtx *ctx = g_new0(struct GSWPE_HandlerCtx, 1);
  ctx->backend = self;
  ctx->name    = g_strdup([name UTF8String]);
  gulong sid = g_signal_connect_data(_userContent,
                                     [detailed UTF8String],
                                     G_CALLBACK(GSWPE_OnScriptMessageReceived),
                                     ctx,
                                     GSWPE_HandlerCtxFree,
                                     (GConnectFlags)0);
  [_handlerSignalIds setObject:[NSNumber numberWithUnsignedLong:(unsigned long)sid]
                        forKey:name];
}

- (void)unregisterScriptMessageHandlerName:(NSString *)name
{
  if (_userContent == NULL || name == nil) {
    return;
  }
  NSNumber *sid = [_handlerSignalIds objectForKey:name];
  if (sid != nil) {
    g_signal_handler_disconnect(_userContent, (gulong)[sid unsignedLongValue]);
    [_handlerSignalIds removeObjectForKey:name];
  }
  webkit_user_content_manager_unregister_script_message_handler(
      _userContent, [name UTF8String], NULL);
}


/* ------------------------------------------------------------------ */
#pragma mark Properties

- (NSString *)currentTitle
{
  if (_view == NULL) return nil;
  const gchar *t = webkit_web_view_get_title(_view);
  return (t != NULL) ? [NSString stringWithUTF8String:t] : nil;
}

- (NSURL *)currentURL
{
  if (_view == NULL) return nil;
  const gchar *u = webkit_web_view_get_uri(_view);
  return (u != NULL) ? [NSURL URLWithString:[NSString stringWithUTF8String:u]] : nil;
}

- (double)currentEstimatedProgress
{
  if (_view == NULL) return 0.0;
  return (double)webkit_web_view_get_estimated_load_progress(_view);
}

- (BOOL)isLoading
{
  if (_view == NULL) return NO;
  return (BOOL)webkit_web_view_is_loading(_view);
}

- (void)setCustomUserAgent:(NSString *)ua
{
  if (ua == _customUserAgent) return;
  [_customUserAgent release];
  _customUserAgent = [ua copy];
  if (_settings != NULL) {
    webkit_settings_set_user_agent(_settings, (ua != nil) ? [ua UTF8String] : NULL);
  }
}

- (NSString *)customUserAgent
{
  return _customUserAgent;
}

- (void)setPageZoom:(CGFloat)z
{
  if (_view == NULL) return;
  if (z < 0.1) z = 0.1;
  if (z > 10.0) z = 10.0;
  webkit_web_view_set_zoom_level(_view, (gdouble)z);
}

- (CGFloat)pageZoom
{
  if (_view == NULL) return 1.0;
  return (CGFloat)webkit_web_view_get_zoom_level(_view);
}


/* ------------------------------------------------------------------ */
#pragma mark Frame buffer

- (NSBitmapImageRep *)takeCurrentFrame
{
  [_frameLock lock];
  NSBitmapImageRep *frame = [_currentFrame retain];
  [_frameLock unlock];
  return [frame autorelease];
}

- (NSSize)currentFrameSize
{
  [_frameLock lock];
  NSSize sz = _currentFrameSize;
  [_frameLock unlock];
  return sz;
}

- (void)deliverFrameFromShmBuffer:(struct wpe_fdo_shm_exported_buffer *)buf
{
  struct wl_shm_buffer *shm = wpe_fdo_shm_exported_buffer_get_shm_buffer(buf);
  if (shm == NULL) {
    wpe_view_backend_exportable_fdo_dispatch_release_shm_exported_buffer(_exportable, buf);
    wpe_view_backend_exportable_fdo_dispatch_frame_complete(_exportable);
    return;
  }

  wl_shm_buffer_begin_access(shm);
  int32_t  w      = wl_shm_buffer_get_width(shm);
  int32_t  h      = wl_shm_buffer_get_height(shm);
  int32_t  stride = wl_shm_buffer_get_stride(shm);
  uint32_t format = wl_shm_buffer_get_format(shm);
  uint8_t *src    = (uint8_t *)wl_shm_buffer_get_data(shm);
  BOOL     hasAlpha = (format == WL_SHM_FORMAT_ARGB8888);

  /* wl_shm ARGB8888 stores each pixel as a 32-bit little-endian word
   * with alpha in the high byte, so bytes in memory are B, G, R, A.
   * NSBitmapImageRep with no bitmapFormat flags expects bytes
   * R, G, B, A.  GNUstep's libs-back ignores the
   * NSAlphaFirstBitmapFormat | NS32BitLittleEndianBitmapFormat hint
   * and reads the first byte as alpha regardless — which makes
   * blue-heavy regions look transparent.  So we keep the swizzle.
   * 32-bit-wide swap is the fast path. */
  NSBitmapImageRep *rep = [[NSBitmapImageRep alloc]
      initWithBitmapDataPlanes:NULL
                    pixelsWide:w
                    pixelsHigh:h
                 bitsPerSample:8
               samplesPerPixel:4
                      hasAlpha:YES
                      isPlanar:NO
                colorSpaceName:NSDeviceRGBColorSpace
                  bitmapFormat:0
                   bytesPerRow:w * 4
                  bitsPerPixel:32];

  uint8_t *dst       = [rep bitmapData];
  NSInteger dstStride = [rep bytesPerRow];

  /* Swap B<->R word-at-a-time.  ~3x faster than the byte-by-byte
   * version because the per-pixel branch is gone and the load/store
   * is a single 32-bit access. */
  uint32_t alphaForce = hasAlpha ? 0u : 0xFF000000u;
  for (int32_t y = 0; y < h; y++) {
    const uint32_t *srow = (const uint32_t *)(src + (intptr_t)y * stride);
    uint32_t       *drow = (uint32_t *)      (dst + (intptr_t)y * dstStride);
    for (int32_t x = 0; x < w; x++) {
      uint32_t p = srow[x];
      /* p memory order: B, G, R, A → uint32 little-endian = ARGB
       * We want destination memory: R, G, B, A → uint32 LE = ABGR */
      drow[x] = ((p & 0x000000FFu) << 16)   /* B → byte 2 (R slot) */
              | ((p & 0x0000FF00u))         /* G unchanged */
              | ((p & 0x00FF0000u) >> 16)   /* R → byte 0 (B slot) */
              | (alphaForce ? alphaForce : (p & 0xFF000000u));
    }
  }
  wl_shm_buffer_end_access(shm);

  [_frameLock lock];
  [_currentFrame release];
  _currentFrame     = rep;          /* take ownership */
  _currentFrameSize = NSMakeSize(w, h);
  [_frameLock unlock];

  wpe_view_backend_exportable_fdo_dispatch_release_shm_exported_buffer(_exportable, buf);
  wpe_view_backend_exportable_fdo_dispatch_frame_complete(_exportable);

  if ([[self host] respondsToSelector:@selector(backendFrameDidChange:)]) {
    [[self host] backendFrameDidChange:self];
  }
}


/* ------------------------------------------------------------------ */
#pragma mark Script dialog -> UI delegate

- (void)handleScriptDialog:(WebKitScriptDialog *)dialog
{
  WebKitScriptDialogType type = webkit_script_dialog_get_dialog_type(dialog);
  const gchar *cmsg = webkit_script_dialog_get_message(dialog);
  NSString *msg = (cmsg != NULL) ? [NSString stringWithUTF8String:cmsg] : @"";

  switch (type) {
    case WEBKIT_SCRIPT_DIALOG_ALERT: {
      webkit_script_dialog_ref(dialog);
      if ([[self host] respondsToSelector:
              @selector(backend:runJavaScriptAlertWithMessage:completion:)]) {
        [[self host] backend:self
            runJavaScriptAlertWithMessage:msg
                                completion:^{
          webkit_script_dialog_unref(dialog);
        }];
      } else {
        webkit_script_dialog_unref(dialog);
      }
      break;
    }
    case WEBKIT_SCRIPT_DIALOG_CONFIRM: {
      webkit_script_dialog_ref(dialog);
      if ([[self host] respondsToSelector:
              @selector(backend:runJavaScriptConfirmWithMessage:completion:)]) {
        [[self host] backend:self
            runJavaScriptConfirmWithMessage:msg
                                  completion:^(BOOL ok) {
          webkit_script_dialog_confirm_set_confirmed(dialog, ok ? TRUE : FALSE);
          webkit_script_dialog_unref(dialog);
        }];
      } else {
        webkit_script_dialog_confirm_set_confirmed(dialog, FALSE);
        webkit_script_dialog_unref(dialog);
      }
      break;
    }
    case WEBKIT_SCRIPT_DIALOG_PROMPT: {
      webkit_script_dialog_ref(dialog);
      const gchar *cdef = webkit_script_dialog_prompt_get_default_text(dialog);
      NSString *def = (cdef != NULL) ? [NSString stringWithUTF8String:cdef] : @"";
      if ([[self host] respondsToSelector:
              @selector(backend:runJavaScriptPromptWithMessage:defaultText:completion:)]) {
        [[self host] backend:self
            runJavaScriptPromptWithMessage:msg
                                defaultText:def
                                 completion:^(NSString *result) {
          webkit_script_dialog_prompt_set_text(dialog,
              (result != nil) ? [result UTF8String] : "");
          webkit_script_dialog_unref(dialog);
        }];
      } else {
        webkit_script_dialog_prompt_set_text(dialog, "");
        webkit_script_dialog_unref(dialog);
      }
      break;
    }
    default:
      /* BEFORE_UNLOAD not specifically handled in v1. */
      break;
  }
}


/* ------------------------------------------------------------------ */
#pragma mark Input dispatch

- (void)dispatchPointerMoveAt:(NSPoint)point
                    modifiers:(uint32_t)modifiers
                    timestamp:(uint32_t)timestamp
{
  if (_exportable == NULL) return;
  struct wpe_view_backend *be =
      wpe_view_backend_exportable_fdo_get_view_backend(_exportable);

  /* WebKit's handleMouseDraggedEvent checks that the motion event's
   * "button" field is Left (= 1 in WPE) — that's how it knows the
   * drag should extend a text selection rather than be a plain hover.
   * Motion events with button=0 cause WebKit to short-circuit out of
   * the drag-selection path.  So derive button from the held-buttons
   * bitmask (lowest-numbered held button wins, matching what real
   * X11/Wayland pointer streams produce). */
  uint32_t button = 0;
  if (modifiers & wpe_input_pointer_modifier_button1)      button = 1;
  else if (modifiers & wpe_input_pointer_modifier_button2) button = 2;
  else if (modifiers & wpe_input_pointer_modifier_button3) button = 3;

  struct wpe_input_pointer_event ev = {
      .type      = wpe_input_pointer_event_type_motion,
      .time      = timestamp,
      .x         = (int)point.x,
      .y         = (int)point.y,
      .button    = button,
      .state     = 0,
      .modifiers = modifiers,
  };
  wpe_view_backend_dispatch_pointer_event(be, &ev);
}

- (void)dispatchPointerButton:(int)button
                      pressed:(BOOL)pressed
                           at:(NSPoint)point
                    modifiers:(uint32_t)modifiers
                    timestamp:(uint32_t)timestamp
{
  if (_exportable == NULL) return;
  struct wpe_view_backend *be =
      wpe_view_backend_exportable_fdo_get_view_backend(_exportable);
  struct wpe_input_pointer_event ev = {
      .type      = wpe_input_pointer_event_type_button,
      .time      = timestamp,
      .x         = (int)point.x,
      .y         = (int)point.y,
      .button    = (uint32_t)button,
      .state     = pressed ? 1u : 0u,
      .modifiers = modifiers,
  };
  wpe_view_backend_dispatch_pointer_event(be, &ev);
}

- (void)dispatchScrollAt:(NSPoint)point
                  deltaX:(double)dx
                  deltaY:(double)dy
               modifiers:(uint32_t)modifiers
               timestamp:(uint32_t)timestamp
{
  if (_exportable == NULL) return;
  struct wpe_view_backend *be =
      wpe_view_backend_exportable_fdo_get_view_backend(_exportable);
  struct wpe_input_axis_2d_event ev = {
      .base = {
          .type      = (enum wpe_input_axis_event_type)
                       (wpe_input_axis_event_type_motion_smooth
                        | wpe_input_axis_event_type_mask_2d),
          .time      = timestamp,
          .x         = (int)point.x,
          .y         = (int)point.y,
          .axis      = 0,
          .value     = 0,
          .modifiers = modifiers,
      },
      .x_axis = dx,
      .y_axis = dy,
  };
  wpe_view_backend_dispatch_axis_event(be, &ev.base);
}

- (void)dispatchKeyCode:(uint32_t)keysym
                pressed:(BOOL)pressed
              modifiers:(uint32_t)modifiers
              timestamp:(uint32_t)timestamp
{
  if (_exportable == NULL) return;
  struct wpe_view_backend *be =
      wpe_view_backend_exportable_fdo_get_view_backend(_exportable);
  struct wpe_input_keyboard_event ev = {
      .time              = timestamp,
      .key_code          = keysym,
      .hardware_key_code = 0,
      .pressed           = pressed ? true : false,
      .modifiers         = modifiers,
  };
  wpe_view_backend_dispatch_keyboard_event(be, &ev);
}


@end


/* ======================================================================
 * The GLib pump.
 *
 * WebKit delivers its signals, IPC replies and GAsync completions on
 * GLib's default main context.  One shared timer on the main run loop
 * drains that context at ~60 Hz, in every run-loop mode.  When nothing
 * is pending an iteration is cheap; while WebKit animates it gives
 * roughly vsync-rate pacing.  (A pollfd-driven pump via
 * g_main_context_prepare/query and libdispatch read sources was tried:
 * it added enough latency on the WebKit-IPC return path that JS
 * completions could miss test deadlines.)
 *
 * It starts on first use and runs for the life of the process: with
 * the first web view, or with the first store operation that needs
 * GLib (a content-rule-list compile, a cookie read), so those complete
 * even before any view exists.  Before, each view ran its own timer,
 * and a store used before any view never completed.
 * ==================================================================== */

@interface _GSWebKitGLibPump : NSObject
@end

static BOOL GSWebKitGLibPumpDraining;
static BOOL GSWebKitActiveThemePumpsGLib(void);
static NSTimer *GSWebKitGLibPumpTimer;
static BOOL GSWebKitGLibPumpDelegated;

@implementation _GSWebKitGLibPump
- (void)drain:(NSTimer *)timer
{
  (void)timer;
  if (GSWebKitActiveThemePumpsGLib()) {
    /* The pump may have started before -GSTheme was selected, for example
     * from a website-data-store operation. Adwaita has installed its own
     * NSRunLoop GLib source by the first timer tick; hand this context to it
     * before either integration dispatches it. */
    GSWebKitGLibPumpDelegated = YES;
    [timer invalidate];
    if (GSWebKitGLibPumpTimer == timer) GSWebKitGLibPumpTimer = nil;
    return;
  }
  /* A GLib callback may present an AppKit modal panel. GNUstep pumps its
   * timers in that panel's nested run loop, which can call this method again
   * while the outer g_main_context_iteration still owns its dispatch source.
   * Re-entering GLib with that source state sometimes reaches g_main_dispatch
   * with no source and aborts. Let the outer drain settle first. */
  if (GSWebKitGLibPumpDraining) return;
  GSWebKitGLibPumpDraining = YES;
  @try {
    GMainContext *ctx = g_main_context_default();
    /* Settle cascades (one source's dispatch readies another) before the
     * run loop gets control back. */
    while (g_main_context_iteration(ctx, FALSE)) {
    }
  } @finally {
    GSWebKitGLibPumpDraining = NO;
  }
  /* GNUstep doesn't say when a window is ordered in or out, nor when an
   * ancestor view is hidden, so the views look for themselves. */
  GSWKUpdateAllViewActivity();
}
@end

static BOOL
GSWebKitActiveThemePumpsGLib(void)
{
  Class cls = NSClassFromString(@"GSTheme");
  if (cls == nil || ![cls respondsToSelector:@selector(theme)]) return NO;
  id theme = [cls performSelector:@selector(theme)];
  if (theme == nil) return NO;
  Class gnome = NSClassFromString(@"GnomeTheme");
  if (gnome != nil && [theme isKindOfClass:gnome]) return YES;
  return [[NSStringFromClass([theme class]) lowercaseString] hasPrefix:@"gnometheme"];
}

static void
GSWebKitStartGLibPumpOnMainThread(void)
{
  if (GSWebKitGLibPumpTimer != nil) return;
  if (GSWebKitActiveThemePumpsGLib()) {
    /* Adwaita owns GnomeThemeGLibRunLoopSource, which pumps the default GLib
     * context through g_main_context_prepare/check/dispatch. Starting a
     * second pump lets Adwaita dispatch recursively through WPE callbacks and
     * can resume the outer g_main_dispatch after its pending entry was nulled. */
    GSWebKitGLibPumpDelegated = YES;
    return;
  }
  GSWebKitGLibPumpDelegated = NO;
  _GSWebKitGLibPump *pump = [[_GSWebKitGLibPump alloc] init];  /* lives forever */
  GSWebKitGLibPumpTimer = [[NSTimer timerWithTimeInterval:1.0 / 60.0
                                                   target:pump
                                                 selector:@selector(drain:)
                                                 userInfo:nil
                                                  repeats:YES] retain];
  [pump release];   /* the timer retains its target */
  /* Name each mode: GNUstep's run loop does not fire a timer added only
   * for NSRunLoopCommonModes in NSDefaultRunLoopMode. */
  NSRunLoop *loop = [NSRunLoop mainRunLoop];
  [loop addTimer:GSWebKitGLibPumpTimer forMode:NSDefaultRunLoopMode];
  [loop addTimer:GSWebKitGLibPumpTimer forMode:NSRunLoopCommonModes];
  [loop addTimer:GSWebKitGLibPumpTimer forMode:NSModalPanelRunLoopMode];
  [loop addTimer:GSWebKitGLibPumpTimer forMode:NSEventTrackingRunLoopMode];
}

void
GSWebKitEnsureGLibPump(void)
{
  if ([NSThread isMainThread]) {
    GSWebKitStartGLibPumpOnMainThread();
  } else {
    dispatch_async(dispatch_get_main_queue(), ^{
      GSWebKitStartGLibPumpOnMainThread();
    });
  }
}

BOOL
GSWebKitGLibPumpIsRunning(void)
{
  return GSWebKitGLibPumpDelegated ||
      (GSWebKitGLibPumpTimer != nil && [GSWebKitGLibPumpTimer isValid]);
}


/* ======================================================================
 * Static C callbacks: trampoline into Objective-C.
 * ==================================================================== */

static void
GSWPE_OnExportShmBuffer(void *data, struct wpe_fdo_shm_exported_buffer *buf)
{
  struct GSWPE_ExportLink *link = (struct GSWPE_ExportLink *)data;
  if (link->owner == nil) {
    wpe_view_backend_exportable_fdo_dispatch_release_shm_exported_buffer(link->exportable, buf);
    wpe_view_backend_exportable_fdo_dispatch_frame_complete(link->exportable);
    return;
  }
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  [link->owner deliverFrameFromShmBuffer:buf];
  [pool release];
}

static void
GSWPE_OnSchemeRequest(WebKitURISchemeRequest *request, gpointer unused)
{
  (void)unused;
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  WebKitWebView *view = webkit_uri_scheme_request_get_web_view(request);
  GSWebKitWPE *backend = (view != NULL && GSWPE_backendsByView != NULL)
      ? g_hash_table_lookup(GSWPE_backendsByView, view) : nil;
  const char *scheme = webkit_uri_scheme_request_get_scheme(request);
  id handler = [backend _schemeHandlerForScheme:
                  [NSString stringWithUTF8String:scheme ?: ""]];
  _GSWKStartSchemeTask(request, handler, [backend host]);
  [pool release];
}

/* WebKit calls this when it frees its view's backend. */
static void
GSWPE_ExportLinkFree(void *data)
{
  struct GSWPE_ExportLink *link = (struct GSWPE_ExportLink *)data;
  wpe_view_backend_exportable_fdo_destroy(link->exportable);
  g_free(link);
}

static void
GSWPE_OnLoadChanged(WebKitWebView *view, WebKitLoadEvent ev, gpointer ud)
{
  (void)view;
  GSWebKitWPE *self = (GSWebKitWPE *)ud;
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  id <GSWebKitBackendHost> host = [self host];
  switch (ev) {
    case WEBKIT_LOAD_STARTED:
      if ([host respondsToSelector:@selector(backendDidStartProvisionalNavigation:)]) {
        [host backendDidStartProvisionalNavigation:self];
      }
      break;
    case WEBKIT_LOAD_COMMITTED:
      if ([host respondsToSelector:@selector(backendDidCommitNavigation:)]) {
        [host backendDidCommitNavigation:self];
      }
      break;
    case WEBKIT_LOAD_FINISHED:
      if ([host respondsToSelector:@selector(backendDidFinishNavigation:)]) {
        [host backendDidFinishNavigation:self];
      }
      break;
    default:
      break;
  }
  [pool release];
}

/* WebKit's navigation type to WKNavigationType: the same order, except
 * that OTHER is -1 in WebKit's public API. */
static NSInteger
GSWPE_NavigationType(WebKitNavigationType t)
{
  switch (t) {
    case WEBKIT_NAVIGATION_TYPE_LINK_CLICKED:     return WKNavigationTypeLinkActivated;
    case WEBKIT_NAVIGATION_TYPE_FORM_SUBMITTED:   return WKNavigationTypeFormSubmitted;
    case WEBKIT_NAVIGATION_TYPE_BACK_FORWARD:     return WKNavigationTypeBackForward;
    case WEBKIT_NAVIGATION_TYPE_RELOAD:           return WKNavigationTypeReload;
    case WEBKIT_NAVIGATION_TYPE_FORM_RESUBMITTED: return WKNavigationTypeFormResubmitted;
    default:                                      return WKNavigationTypeOther;
  }
}

/* A block that gives the host's answer (a WKNavigationActionPolicy or
 * WKNavigationResponsePolicy: the values are the same) to a decision.
 * The first answer wins.  Autoreleased; holds a ref on the decision. */
static void (^GSWPE_Decider(WebKitPolicyDecision *decision))(NSInteger)
{
  g_object_ref(decision);
  __block BOOL decided = NO;
  return [[^(NSInteger policy) {
    if (decided) return;
    decided = YES;
    if (policy == WKNavigationActionPolicyAllow) {
      webkit_policy_decision_use(decision);
    } else if (policy == WKNavigationActionPolicyDownload) {
      webkit_policy_decision_download(decision);
    } else {
      webkit_policy_decision_ignore(decision);
    }
    g_object_unref(decision);
  } copy] autorelease];
}

static gboolean
GSWPE_DecideResponse(GSWebKitWPE *self, WebKitPolicyDecision *decision)
{
  id <GSWebKitBackendHost> host = [self host];
  if (host == nil
      || ![host respondsToSelector:@selector(backendWantsResponsePolicy:)]
      || ![host backendWantsResponsePolicy:self]) {
    return FALSE;
  }
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  WebKitResponsePolicyDecision *rd = WEBKIT_RESPONSE_POLICY_DECISION(decision);
  NSURLResponse *response =
      [GSWPE_CopyResponse(webkit_response_policy_decision_get_response(rd)) autorelease];
  [host backend:self
      decidePolicyForResponse:response
                    mainFrame:webkit_response_policy_decision_is_main_frame_main_resource(rd)
              canShowMIMEType:webkit_response_policy_decision_is_mime_type_supported(rd)
                     decision:GSWPE_Decider(decision)];
  [pool release];
  return TRUE;
}

/* decide-policy: navigation and new-window actions go to the host's
 * policy (WKNavigationDelegate -decidePolicyForNavigationAction:), and
 * responses to its -decidePolicyForNavigationResponse:.  Without those
 * methods WebKit's default stands.  The decision is held (ref'd) until
 * the host decides, which may be later. */
static gboolean
GSWPE_OnDecidePolicy(WebKitWebView *view, WebKitPolicyDecision *decision,
                     WebKitPolicyDecisionType type, gpointer ud)
{
  (void)view;
  if (type == WEBKIT_POLICY_DECISION_TYPE_RESPONSE) {
    return GSWPE_DecideResponse((GSWebKitWPE *)ud, decision);
  }
  if (type != WEBKIT_POLICY_DECISION_TYPE_NAVIGATION_ACTION
      && type != WEBKIT_POLICY_DECISION_TYPE_NEW_WINDOW_ACTION) {
    return FALSE;
  }
  GSWebKitWPE *self = (GSWebKitWPE *)ud;
  id <GSWebKitBackendHost> host = [self host];
  if (host == nil
      || ![host respondsToSelector:@selector(backendWantsNavigationPolicy:)]
      || ![host backendWantsNavigationPolicy:self]) {
    return FALSE;
  }

  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  WebKitNavigationAction *action =
      webkit_navigation_policy_decision_get_navigation_action(
          WEBKIT_NAVIGATION_POLICY_DECISION(decision));
  WebKitURIRequest *req = (action != NULL)
      ? webkit_navigation_action_get_request(action) : NULL;
  const gchar *curi = (req != NULL) ? webkit_uri_request_get_uri(req) : NULL;
  NSString *uri = (curi != NULL) ? [NSString stringWithUTF8String:curi] : nil;
  NSURL *url = ([uri length] > 0) ? [NSURL URLWithString:uri] : nil;
  NSInteger navType = (action != NULL)
      ? GSWPE_NavigationType(webkit_navigation_action_get_navigation_type(action))
      : WKNavigationTypeOther;

  [host backend:self
      decidePolicyForNavigationToURL:url
                      navigationType:navType
                         isNewWindow:(type == WEBKIT_POLICY_DECISION_TYPE_NEW_WINDOW_ACTION)
                            decision:GSWPE_Decider(decision)];
  [pool release];
  return TRUE;
}

/* WebKit's error as the domain and code Apple's WebKit gives for it.
 * WPE's policy errors already use WebKitErrorDomain's numbers; the rest
 * stay WKErrorUnknown. */
static void
GSWPE_ErrorDomainAndCode(const GError *err, NSString **domain, NSInteger *code)
{
  *domain = WKErrorDomain;
  *code = WKErrorUnknown;
  if (err == NULL) return;
  if (err->domain == WEBKIT_POLICY_ERROR) {
    switch (err->code) {
      case WEBKIT_POLICY_ERROR_CANNOT_SHOW_MIME_TYPE:
      case WEBKIT_POLICY_ERROR_CANNOT_SHOW_URI:
      case WEBKIT_POLICY_ERROR_FRAME_LOAD_INTERRUPTED_BY_POLICY_CHANGE:
      case WEBKIT_POLICY_ERROR_CANNOT_USE_RESTRICTED_PORT:
        *domain = WebKitErrorDomain;
        *code = err->code;
        break;
      default:
        break;
    }
  } else if (err->domain == WEBKIT_NETWORK_ERROR) {
    switch (err->code) {
      case WEBKIT_NETWORK_ERROR_CANCELLED:
        *domain = NSURLErrorDomain; *code = NSURLErrorCancelled; break;
      case WEBKIT_NETWORK_ERROR_UNKNOWN_PROTOCOL:
        *domain = NSURLErrorDomain; *code = NSURLErrorUnsupportedURL; break;
      case WEBKIT_NETWORK_ERROR_FILE_DOES_NOT_EXIST:
        *domain = NSURLErrorDomain; *code = NSURLErrorFileDoesNotExist; break;
      default:
        break;
    }
  }
}

static gboolean
GSWPE_OnLoadFailed(WebKitWebView *view, WebKitLoadEvent ev,
                   const gchar *uri, GError *err, gpointer ud)
{
  (void)view;
  GSWebKitWPE *self = (GSWebKitWPE *)ud;
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  id <GSWebKitBackendHost> host = [self host];

  NSString *desc = (err != NULL && err->message != NULL)
      ? [NSString stringWithUTF8String:err->message]
      : @"Navigation failed";
  NSMutableDictionary *info = [NSMutableDictionary dictionaryWithObject:desc
                                                                 forKey:NSLocalizedDescriptionKey];
  /* The page that failed, as Apple's WKWebView reports it: a host can
   * say which address was blocked or unreachable. */
  NSString *failing = (uri != NULL) ? [NSString stringWithUTF8String:uri] : nil;
  if ([failing length] > 0) {
    [info setObject:failing forKey:NSURLErrorFailingURLStringErrorKey];
    NSURL *url = [NSURL URLWithString:failing];
    if (url != nil) {
      [info setObject:url forKey:NSURLErrorFailingURLErrorKey];
    }
  }
  NSString *domain;
  NSInteger code;
  GSWPE_ErrorDomainAndCode(err, &domain, &code);
  NSError *nserr = [NSError errorWithDomain:domain code:code userInfo:info];

  BOOL provisional = (ev == WEBKIT_LOAD_STARTED || ev == WEBKIT_LOAD_REDIRECTED);
  if ([host respondsToSelector:@selector(backend:didFailNavigationWithError:provisional:)]) {
    [host backend:self didFailNavigationWithError:nserr provisional:provisional];
  }
  [pool release];
  return FALSE;  /* let default handler run too */
}

static void
GSWPE_OnNotifyTitle(GObject *src, GParamSpec *spec, gpointer ud)
{
  (void)spec;
  GSWebKitWPE *self = (GSWebKitWPE *)ud;
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  const gchar *t = webkit_web_view_get_title(WEBKIT_WEB_VIEW(src));
  NSString *title = (t != NULL) ? [NSString stringWithUTF8String:t] : @"";
  id <GSWebKitBackendHost> host = [self host];
  if ([host respondsToSelector:@selector(backend:didChangeTitle:)]) {
    [host backend:self didChangeTitle:title];
  }
  [pool release];
}

static void
GSWPE_OnNotifyURI(GObject *src, GParamSpec *spec, gpointer ud)
{
  (void)spec;
  GSWebKitWPE *self = (GSWebKitWPE *)ud;
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  const gchar *u = webkit_web_view_get_uri(WEBKIT_WEB_VIEW(src));
  NSURL *url = (u != NULL)
      ? [NSURL URLWithString:[NSString stringWithUTF8String:u]]
      : nil;
  id <GSWebKitBackendHost> host = [self host];
  if (url != nil
      && [host respondsToSelector:@selector(backend:didChangeURL:)]) {
    [host backend:self didChangeURL:url];
  }
  [pool release];
}

static void
GSWPE_OnNotifyProgress(GObject *src, GParamSpec *spec, gpointer ud)
{
  (void)spec;
  GSWebKitWPE *self = (GSWebKitWPE *)ud;
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  gdouble p = webkit_web_view_get_estimated_load_progress(WEBKIT_WEB_VIEW(src));
  id <GSWebKitBackendHost> host = [self host];
  if ([host respondsToSelector:@selector(backend:didChangeEstimatedProgress:)]) {
    [host backend:self didChangeEstimatedProgress:(double)p];
  }
  [pool release];
}

static void
GSWPE_OnNotifyIsLoading(GObject *src, GParamSpec *spec, gpointer ud)
{
  (void)spec;
  GSWebKitWPE *self = (GSWebKitWPE *)ud;
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  gboolean loading = webkit_web_view_is_loading(WEBKIT_WEB_VIEW(src));
  id <GSWebKitBackendHost> host = [self host];
  if ([host respondsToSelector:@selector(backend:didChangeIsLoading:)]) {
    [host backend:self didChangeIsLoading:(BOOL)loading];
  }
  [pool release];
}

static void
GSWPE_OnMouseTargetChanged(WebKitWebView *view, WebKitHitTestResult *hit,
                           guint modifiers, gpointer ud)
{
  (void)view; (void)modifiers;
  GSWebKitWPE *self = (GSWebKitWPE *)ud;
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];

  BOOL isLink     = webkit_hit_test_result_context_is_link(hit);
  BOOL isImage    = webkit_hit_test_result_context_is_image(hit);
  BOOL isMedia    = webkit_hit_test_result_context_is_media(hit);
  BOOL isEditable = webkit_hit_test_result_context_is_editable(hit);
  BOOL isSelection= webkit_hit_test_result_context_is_selection(hit);

  NSString *token = @"default";
  if (isLink) {
    token = @"pointer";
  } else if (isEditable || isSelection) {
    token = @"text";
  }

  NSMutableDictionary *info = [NSMutableDictionary dictionary];
  [info setObject:[NSNumber numberWithBool:isLink]      forKey:GSWebKitMouseTargetIsLink];
  [info setObject:[NSNumber numberWithBool:isImage]     forKey:GSWebKitMouseTargetIsImage];
  [info setObject:[NSNumber numberWithBool:isMedia]     forKey:GSWebKitMouseTargetIsMedia];
  [info setObject:[NSNumber numberWithBool:isEditable]  forKey:GSWebKitMouseTargetIsEditable];
  [info setObject:[NSNumber numberWithBool:isSelection] forKey:GSWebKitMouseTargetIsSelection];
  if (isLink) {
    const gchar *u = webkit_hit_test_result_get_link_uri(hit);
    if (u != NULL) [info setObject:[NSString stringWithUTF8String:u]
                            forKey:GSWebKitMouseTargetLinkURL];
  }
  if (isImage) {
    const gchar *u = webkit_hit_test_result_get_image_uri(hit);
    if (u != NULL) [info setObject:[NSString stringWithUTF8String:u]
                            forKey:GSWebKitMouseTargetImageURL];
  }
  if (isMedia) {
    const gchar *u = webkit_hit_test_result_get_media_uri(hit);
    if (u != NULL) [info setObject:[NSString stringWithUTF8String:u]
                            forKey:GSWebKitMouseTargetMediaURL];
  }

  id <GSWebKitBackendHost> host = [self host];
  if ([host respondsToSelector:@selector(backend:didChangeMouseCursor:)]) {
    [host backend:self didChangeMouseCursor:token];
  }
  if ([host respondsToSelector:@selector(backend:didChangeMouseTargetInfo:)]) {
    [host backend:self didChangeMouseTargetInfo:info];
  }
  [pool release];
}

/* ------------------------------------------------------------------ */
#pragma mark Download bridge

static NSURLResponse *
GSWPE_CopyResponse(WebKitURIResponse *r)
{
  const gchar *uri = (r != NULL) ? webkit_uri_response_get_uri(r) : NULL;
  const gchar *mime = (r != NULL) ? webkit_uri_response_get_mime_type(r) : NULL;
  guint64 length = (r != NULL) ? webkit_uri_response_get_content_length(r) : 0;
  NSString *u = (uri != NULL) ? [NSString stringWithUTF8String:uri] : nil;
  return [[NSURLResponse alloc]
              initWithURL:(u != nil) ? [NSURL URLWithString:u] : nil
                 MIMEType:(mime != NULL) ? [NSString stringWithUTF8String:mime] : nil
    expectedContentLength:(length > 0) ? (NSInteger)length : -1
         textEncodingName:nil];
}

static void
GSWPE_OnDownloadStarted(GObject *source, WebKitDownload *download, gpointer ud)
{
  (void)source;
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  [(GSWebKitWPE *)ud _downloadStarted:download];
  [pool release];
}

/* For the rest, ud is the _GSWPEDownload, which disconnects the signals
 * before it goes. */
static gboolean
GSWPE_OnDownloadDecideDestination(WebKitDownload *download,
                                  const gchar *suggested, gpointer ud)
{
  (void)download;
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  [[[(_GSWPEDownload *)ud retain] autorelease] decideDestination:suggested];
  [pool release];
  return TRUE;   /* the destination is set now or later */
}

static void
GSWPE_OnDownloadReceivedData(WebKitDownload *download, guint64 length, gpointer ud)
{
  (void)download; (void)length;
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  [[[(_GSWPEDownload *)ud retain] autorelease] receivedData];
  [pool release];
}

static void
GSWPE_OnDownloadFailed(WebKitDownload *download, GError *err, gpointer ud)
{
  (void)download;
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  [[[(_GSWPEDownload *)ud retain] autorelease] failed:err];
  [pool release];
}

static void
GSWPE_OnDownloadFinished(WebKitDownload *download, gpointer ud)
{
  (void)download;
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  [[[(_GSWPEDownload *)ud retain] autorelease] finished];
  [pool release];
}

@implementation _GSWPEDownload

- (instancetype)initWithDownload:(WebKitDownload *)download backend:(GSWebKitWPE *)backend
{
  self = [super init];
  if (self != nil) {
    _download = g_object_ref(download);
    _backend = backend;
    WebKitURIRequest *req = webkit_download_get_request(download);
    const gchar *uri = (req != NULL) ? webkit_uri_request_get_uri(req) : NULL;
    NSString *u = (uri != NULL) ? [NSString stringWithUTF8String:uri] : nil;
    NSURL *url = (u != nil) ? [NSURL URLWithString:u] : nil;
    _public = [[WKDownload alloc]
        _initWithEngineHandle:self
                      request:(url != nil) ? [NSURLRequest requestWithURL:url] : nil
                      webView:(WKWebView *)[backend host]];
    g_signal_connect(download, "decide-destination",
                     G_CALLBACK(GSWPE_OnDownloadDecideDestination), self);
    g_signal_connect(download, "received-data",
                     G_CALLBACK(GSWPE_OnDownloadReceivedData), self);
    g_signal_connect(download, "failed", G_CALLBACK(GSWPE_OnDownloadFailed), self);
    g_signal_connect(download, "finished", G_CALLBACK(GSWPE_OnDownloadFinished), self);
  }
  return self;
}

- (WKDownload *)publicDownload
{
  return _public;
}

/* Lets go of the engine's download and the app's.  Ends the retain cycle
 * between self and _public. */
- (void)_end
{
  if (_download == NULL) return;
  [[self retain] autorelease];
  WebKitDownload *download = _download;
  _download = NULL;
  g_signal_handlers_disconnect_by_data(download, self);
  g_object_unref(download);
  GSWebKitWPE *backend = _backend;
  _backend = nil;
  [_public _detach];
  [_public autorelease];
  _public = nil;
  [backend _downloadEnded:self];
}

- (void)_runCancelBlocks
{
  NSArray *blocks = [_cancelBlocks autorelease];
  _cancelBlocks = nil;
  for (void (^block)(void) in blocks) block();
}

/* The view is closing. */
- (void)abandon
{
  if (_download == NULL) return;
  [[self retain] autorelease];
  WebKitDownload *download = g_object_ref(_download);
  [self _end];
  webkit_download_cancel(download);
  g_object_unref(download);
  [self _runCancelBlocks];
}

- (void)cancelWithCompletion:(void (^)(void))completion
{
  if (_download == NULL) {
    completion();
    return;
  }
  if (_cancelBlocks == nil) _cancelBlocks = [[NSMutableArray alloc] init];
  [_cancelBlocks addObject:[[completion copy] autorelease]];
  if (_cancelled) return;
  _cancelled = YES;
  webkit_download_cancel(_download);   /* then "failed" and "finished" */
}

- (void)decideDestination:(const gchar *)suggested
{
  NSString *name = (suggested != NULL) ? [NSString stringWithUTF8String:suggested] : nil;
  NSURLResponse *response =
      [GSWPE_CopyResponse(webkit_download_get_response(_download)) autorelease];
  __block BOOL decided = NO;
  /* A save panel runs the run loop, so the download can end meanwhile. */
  WKDownload *pub = [[_public retain] autorelease];
  [pub _decideDestinationUsingResponse:response
                         suggestedFilename:name ?: @"download"
                                completion:^(NSURL *destination, BOOL overwrite) {
    if (decided) return;
    decided = YES;
    if (_download == NULL || _cancelled) return;
    if (![destination isFileURL]) {
      [self cancelWithCompletion:^{}];
      return;
    }
    webkit_download_set_allow_overwrite(_download, overwrite);
    webkit_download_set_destination(_download,
                                    [[destination path] fileSystemRepresentation]);
  }];
}

- (void)receivedData
{
  WebKitURIResponse *r = webkit_download_get_response(_download);
  guint64 total = (r != NULL) ? webkit_uri_response_get_content_length(r) : 0;
  [_public _setProgressCompletedUnitCount:
               (int64_t)webkit_download_get_received_data_length(_download)
                                    total:(total > 0) ? (int64_t)total : -1];
}

- (void)failed:(GError *)err
{
  NSString *desc = (err != NULL && err->message != NULL)
      ? [NSString stringWithUTF8String:err->message] : @"Download failed";
  [_error release];
  _error = [[NSError errorWithDomain:WKErrorDomain
                                code:WKErrorUnknown
                            userInfo:[NSDictionary dictionaryWithObject:desc
                                          forKey:NSLocalizedDescriptionKey]] retain];
}

/* Follows "failed", too. */
- (void)finished
{
  WKDownload *pub = [[_public retain] autorelease];
  [self _end];
  if (_cancelled) {
    [self _runCancelBlocks];
  } else if (_error != nil) {
    [pub _didFailWithError:_error];
  } else {
    [pub _didFinish];
  }
}

- (void)dealloc
{
  [_error release];
  [_cancelBlocks release];
  [super dealloc];
}

@end


static gboolean
GSWPE_OnRunFileChooser(WebKitWebView *view, WebKitFileChooserRequest *request, gpointer ud)
{
  (void)view;
  GSWebKitWPE *self = (GSWebKitWPE *)ud;
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];

  gboolean multiple = webkit_file_chooser_request_get_select_multiple(request);
  const gchar * const *mimes = webkit_file_chooser_request_get_mime_types(request);
  NSMutableArray *mimeTypes = [NSMutableArray array];
  if (mimes != NULL) {
    for (int i = 0; mimes[i] != NULL; i++) {
      [mimeTypes addObject:[NSString stringWithUTF8String:mimes[i]]];
    }
  }

  /* Keep the request alive across the async NSOpenPanel callback. */
  g_object_ref(request);

  id <GSWebKitBackendHost> host = [self host];
  if (![host respondsToSelector:
          @selector(backend:runFileChooserAllowingMultiple:mimeTypes:completion:)]) {
    webkit_file_chooser_request_cancel(request);
    g_object_unref(request);
    [pool release];
    return TRUE;
  }

  [host backend:self
      runFileChooserAllowingMultiple:(BOOL)multiple
                           mimeTypes:mimeTypes
                          completion:^(NSArray *urls) {
    if ([urls count] == 0) {
      webkit_file_chooser_request_cancel(request);
    } else {
      NSUInteger n = [urls count];
      const gchar **paths = g_new0(const gchar *, n + 1);
      for (NSUInteger i = 0; i < n; i++) {
        NSURL *u = [urls objectAtIndex:i];
        paths[i] = [[u path] UTF8String];
      }
      webkit_file_chooser_request_select_files(request, paths);
      g_free(paths);
    }
    g_object_unref(request);
  }];

  [pool release];
  return TRUE;
}

static gboolean
GSWPE_OnScriptDialog(WebKitWebView *view, WebKitScriptDialog *dialog, gpointer ud)
{
  (void)view;
  GSWebKitWPE *self = (GSWebKitWPE *)ud;
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  [self handleScriptDialog:dialog];
  [pool release];
  return TRUE;  /* tell WebKit we'll deal with it */
}

static void
GSWPE_OnScriptMessageReceived(WebKitUserContentManager *mgr,
                              JSCValue *value, gpointer ud)
{
  (void)mgr;
  struct GSWPE_HandlerCtx *ctx = (struct GSWPE_HandlerCtx *)ud;
  if (ctx == NULL || ctx->backend == nil) {
    return;
  }
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  id body = GSWPE_ConvertJSCValue(value, NULL);
  NSString *name = (ctx->name != NULL)
      ? [NSString stringWithUTF8String:ctx->name] : @"";
  id <GSWebKitBackendHost> host = [ctx->backend host];
  if ([host respondsToSelector:@selector(backend:didReceiveScriptMessageWithName:body:)]) {
    [host backend:ctx->backend
        didReceiveScriptMessageWithName:name
                                   body:body];
  }
  [pool release];
}

static void
GSWPE_HandlerCtxFree(gpointer data, GClosure *closure)
{
  (void)closure;
  struct GSWPE_HandlerCtx *ctx = (struct GSWPE_HandlerCtx *)data;
  if (ctx == NULL) return;
  if (ctx->name != NULL) g_free(ctx->name);
  g_free(ctx);
}

static void
GSWPE_OnEvaluateJavaScriptFinished(GObject *source, GAsyncResult *result, gpointer ud)
{
  WebKitWebView *view = WEBKIT_WEB_VIEW(source);
  struct GSWPE_PendingEval *pending = (struct GSWPE_PendingEval *)ud;

  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];

  GError *gerror = NULL;
  JSCValue *value = webkit_web_view_evaluate_javascript_finish(view, result, &gerror);

  id objcResult  = nil;
  NSError *nserr = nil;

  if (gerror != NULL) {
    NSString *desc = (gerror->message != NULL)
        ? [NSString stringWithUTF8String:gerror->message]
        : @"JavaScript evaluation failed";
    nserr = [NSError errorWithDomain:WKErrorDomain
                                code:WKErrorJavaScriptExceptionOccurred
                            userInfo:[NSDictionary dictionaryWithObject:desc
                                                                 forKey:NSLocalizedDescriptionKey]];
    g_error_free(gerror);
  } else if (value != NULL) {
    NSError *convErr = nil;
    objcResult = GSWPE_ConvertJSCValue(value, &convErr);
    if (convErr != nil && objcResult == nil) {
      nserr = convErr;
    }
    g_object_unref(value);
  }

  if (pending != NULL) {
    if (pending->block != NULL) {
      pending->block(objcResult, nserr);
      Block_release(pending->block);
    }
    g_free(pending);
  }
  [pool release];
}


static id
GSWPE_ConvertJSCValue(JSCValue *value, NSError **outError)
{
  if (value == NULL || jsc_value_is_undefined(value)) {
    return nil;
  }
  if (jsc_value_is_null(value)) {
    return [NSNull null];
  }
  if (jsc_value_is_boolean(value)) {
    return [NSNumber numberWithBool:(BOOL)jsc_value_to_boolean(value)];
  }
  if (jsc_value_is_number(value)) {
    return [NSNumber numberWithDouble:(double)jsc_value_to_double(value)];
  }
  if (jsc_value_is_string(value)) {
    gchar *s = jsc_value_to_string(value);
    NSString *out = (s != NULL) ? [NSString stringWithUTF8String:s] : @"";
    g_free(s);
    return out;
  }
  if (jsc_value_is_array(value)) {
    NSMutableArray *arr = [NSMutableArray array];
    gint32 i = 0;
    while (TRUE) {
      JSCValue *elem = jsc_value_object_get_property_at_index(value, (guint32)i);
      if (elem == NULL || jsc_value_is_undefined(elem)) {
        if (elem != NULL) g_object_unref(elem);
        break;
      }
      id converted = GSWPE_ConvertJSCValue(elem, NULL);
      [arr addObject:(converted != nil) ? converted : (id)[NSNull null]];
      g_object_unref(elem);
      i++;
    }
    return arr;
  }
  if (jsc_value_is_object(value)) {
    NSMutableDictionary *dict = [NSMutableDictionary dictionary];
    gchar **names = jsc_value_object_enumerate_properties(value);
    if (names != NULL) {
      for (gchar **p = names; *p != NULL; p++) {
        JSCValue *prop = jsc_value_object_get_property(value, *p);
        if (prop != NULL) {
          id converted = GSWPE_ConvertJSCValue(prop, NULL);
          if (converted != nil) {
            [dict setObject:converted forKey:[NSString stringWithUTF8String:*p]];
          }
          g_object_unref(prop);
        }
      }
      g_strfreev(names);
    }
    return dict;
  }

  if (outError != NULL) {
    *outError = [NSError errorWithDomain:WKErrorDomain
                                    code:WKErrorJavaScriptResultTypeIsUnsupported
                                userInfo:nil];
  }
  return nil;
}
