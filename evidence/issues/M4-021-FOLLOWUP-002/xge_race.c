/* M4-021-FOLLOWUP-002 (#405) probe: N threads, each on its own Display, repeat
 * XOpenDisplay -> XRRQueryExtension (first libXext-based extension use: XextAddDisplay, which
 * registers the display with libXext's process-global XGE list) -> XCloseDisplay.
 * LOCKED=1 runs open+query and close under one process-wide mutex. */
#include <X11/Xlib.h>
#include <X11/extensions/Xrandr.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
static pthread_mutex_t lifecycle = PTHREAD_MUTEX_INITIALIZER;
static int locked, iterations;
static void *worker(void *arg) {
  (void)arg;
  for (int i = 0; i < iterations; i++) {
    if (locked) pthread_mutex_lock(&lifecycle);
    Display *d = XOpenDisplay(NULL);
    if (!d) { fprintf(stderr, "open failed\n"); exit(2); }
    int ev, er;
    XRRQueryExtension(d, &ev, &er);
    if (locked) pthread_mutex_unlock(&lifecycle);
    if (locked) pthread_mutex_lock(&lifecycle);
    XCloseDisplay(d);
    if (locked) pthread_mutex_unlock(&lifecycle);
  }
  return NULL;
}
int main(int argc, char **argv) {
  int threads = argc > 1 ? atoi(argv[1]) : 8;
  iterations = argc > 2 ? atoi(argv[2]) : 200;
  locked = getenv("LOCKED") && atoi(getenv("LOCKED"));
  if (!XInitThreads()) return 3;
  /* The server-reset sentinel: a plain connection with no extension, so XGE's count can
   * still reach zero. */
  Display *anchor = XOpenDisplay(NULL);
  if (!anchor) return 4;
  pthread_t t[64];
  for (int i = 0; i < threads; i++) pthread_create(&t[i], NULL, worker, NULL);
  for (int i = 0; i < threads; i++) pthread_join(t[i], NULL);
  printf("done: %d threads x %d iterations, locked=%d\n", threads, iterations, locked);
  return 0;
}
