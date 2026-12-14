/* LD_PRELOAD shim for test_draw_windows: logs each XCreateWindow call
 * as "XCW_COUNT <n>" on stderr, so a test can count the X windows an
 * app makes. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdio.h>
#include <X11/Xlib.h>

static int count;

Window XCreateWindow(Display *d, Window parent, int x, int y,
                     unsigned int w, unsigned int h, unsigned int border,
                     int depth, unsigned int cls, Visual *visual,
                     unsigned long mask, XSetWindowAttributes *attrs)
{
  static Window (*real)(Display *, Window, int, int, unsigned int,
                        unsigned int, unsigned int, int, unsigned int,
                        Visual *, unsigned long, XSetWindowAttributes *);
  if (real == NULL) {
    real = (Window (*)(Display *, Window, int, int, unsigned int,
                       unsigned int, unsigned int, int, unsigned int,
                       Visual *, unsigned long, XSetWindowAttributes *))
        dlsym(RTLD_NEXT, "XCreateWindow");
  }
  fprintf(stderr, "XCW_COUNT %d\n", ++count);
  return real(d, parent, x, y, w, h, border, depth, cls, visual, mask, attrs);
}
