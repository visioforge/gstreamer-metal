/* iOS refuses GPU work while the app is in the background: the elements give
 * out their last picture again, and everything else that goes wrong on the
 * GPU stays an error (visioforge/MediaFrameworkDotnet#7696).
 *
 * macOS never refuses, so the test does: the command buffer class of the
 * default device answers commit, waitUntilCompleted, status and error as iOS
 * does, and runs nothing. The app's way to the background and back is the
 * three UIApplication notifications, posted by name.
 *
 * Every frame is one solid grey. Exit code 0 means every check passed. */

#include <stdio.h>
#include <unistd.h>
#include <gst/gst.h>
#include <gst/check/gstharness.h>
#include <gst/video/video.h>
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>

#define FRAME (GST_SECOND / 30)

static int failures = 0;

#define CHECK(cond, ...) G_STMT_START { \
  gboolean ok_ = (cond); \
  printf (ok_ ? "  PASS  " : "  FAIL  "); \
  printf (__VA_ARGS__); \
  printf ("\n"); \
  if (!ok_) failures++; \
} G_STMT_END

/* --- The GPU that refuses --- */

static int commits = 0;
/* The commit from which on the GPU answers with refuse_code, or G_MAXINT */
static int refuse_from = G_MAXINT;
static NSInteger refuse_code = MTLCommandBufferErrorNotPermitted;
static char refused_key;

static void (*real_commit) (id, SEL);
static void (*real_wait) (id, SEL);
static MTLCommandBufferStatus (*real_status) (id, SEL);
static NSError *(*real_error) (id, SEL);

static NSError *
refusal (id self)
{
  return objc_getAssociatedObject (self, &refused_key);
}

static void
fake_commit (id self, SEL sel)
{
  if (++commits < refuse_from) {
    real_commit (self, sel);
    return;
  }
  objc_setAssociatedObject (self, &refused_key,
      [NSError errorWithDomain:MTLCommandBufferErrorDomain code:refuse_code
                      userInfo:nil], OBJC_ASSOCIATION_RETAIN);
}

static void
fake_wait (id self, SEL sel)
{
  if (!refusal (self))
    real_wait (self, sel);
}

static MTLCommandBufferStatus
fake_status (id self, SEL sel)
{
  return refusal (self) ? MTLCommandBufferStatusError : real_status (self, sel);
}

static NSError *
fake_error (id self, SEL sel)
{
  NSError *error = refusal (self);
  return error ? error : real_error (self, sel);
}

static void
replace (Class cls, SEL sel, IMP fake, void *real)
{
  Method m = class_getInstanceMethod (cls, sel);
  *(IMP *) real = method_getImplementation (m);
  class_replaceMethod (cls, sel, fake, method_getTypeEncoding (m));
}

static void
install_fake_gpu (void)
{
  NSMutableSet *done = [NSMutableSet set];
  for (id<MTLDevice> dev in MTLCopyAllDevices ()) {
    Class cls = object_getClass ([[dev newCommandQueue] commandBuffer]);
    if ([done containsObject:cls])
      continue;
    g_assert (done.count == 0);
    [done addObject:cls];
    replace (cls, @selector (commit), (IMP) fake_commit, &real_commit);
    replace (cls, @selector (waitUntilCompleted), (IMP) fake_wait, &real_wait);
    replace (cls, @selector (status), (IMP) fake_status, &real_status);
    replace (cls, @selector (error), (IMP) fake_error, &real_error);
  }
}

static void
gpu_refuses (NSInteger code)
{
  refuse_code = code;
  refuse_from = commits + 1;
}

static void
gpu_works (void)
{
  refuse_from = G_MAXINT;
}

static void
app (const char *what)
{
  NSString *name =
      [NSString stringWithFormat:@"UIApplication%sNotification", what];
  [[NSNotificationCenter defaultCenter] postNotificationName:name object:nil];
}

/* --- The log lines of the shared category --- */

static int log_lines = 0;

static void
count_log (GstDebugCategory * category, GstDebugLevel level, const gchar * file,
    const gchar * function, gint line, GObject * object,
    GstDebugMessage * message, gpointer data)
{
  if (level <= GST_LEVEL_WARNING &&
      !g_strcmp0 (gst_debug_category_get_name (category), "vfmetal"))
    log_lines++;
}

/* --- Sources beside the element, to make its pipeline live or not --- */

/* A source with an HTTP location that does not call itself live, as
 * souphttpsrc */
static GstURIType http_type (GType type) { return GST_URI_SRC; }
static const gchar *const *
http_protocols (GType type)
{
  static const gchar *protocols[] = { "http", NULL };
  return protocols;
}
static gchar *
http_uri (GstURIHandler * handler)
{
  return g_strdup ("http://camera/video");
}
static void
http_handler_init (gpointer iface, gpointer data)
{
  ((GstURIHandlerInterface *) iface)->get_type = http_type;
  ((GstURIHandlerInterface *) iface)->get_protocols = http_protocols;
  ((GstURIHandlerInterface *) iface)->get_uri = http_uri;
}
typedef GstElement HttpSrc;
typedef GstElementClass HttpSrcClass;
G_DEFINE_TYPE_WITH_CODE (HttpSrc, http_src, GST_TYPE_ELEMENT,
    G_IMPLEMENT_INTERFACE (GST_TYPE_URI_HANDLER, http_handler_init));
static void http_src_class_init (HttpSrcClass * klass) { }
static void
http_src_init (HttpSrc * self)
{
  GST_OBJECT_FLAG_SET (self, GST_ELEMENT_FLAG_SOURCE);
}

static gint64 input_duration = -1;

static gboolean
input_query (GstPad * pad, GstObject * parent, GstQuery * query)
{
  if (GST_QUERY_TYPE (query) != GST_QUERY_DURATION || input_duration < 0)
    return gst_pad_query_default (pad, parent, query);
  gst_query_set_duration (query, GST_FORMAT_TIME, input_duration);
  return TRUE;
}

static GstElement *
fake_source (gboolean live)
{
  GstElement *source = gst_element_factory_make ("fakesrc", NULL);
  g_object_set (source, "is-live", live, NULL);
  return source;
}

/* --- Frames --- */

typedef struct
{
  const char *name;
  const char *element;
  const char *properties;
  const char *in_format;
  const char *out_format;
  int out_size;
  const char *extra_caps;
} Case;

static GstClockTime pts;
static int in_size = 64;
static gboolean progressive = FALSE;

static void
set_input_size (GstHarness * h, const Case * c, int size)
{
  in_size = size;
  gchar *in = g_strdup_printf ("video/x-raw,format=%s,width=%d,height=%d,"
      "framerate=30/1%s", c->in_format, size, size, c->extra_caps);
  gst_harness_set_src_caps_str (h, in);
  g_free (in);
}

static void
set_properties (GstHarness * h, const char *properties)
{
  gchar **props = g_strsplit (properties, " ", -1);
  for (int i = 0; props[i] && props[i][0]; i++) {
    gchar **kv = g_strsplit (props[i], "=", 2);
    gst_util_set_object_arg (G_OBJECT (h->element), kv[0], kv[1]);
    g_strfreev (kv);
  }
  g_strfreev (props);
}

/* The element in one pipeline with @source; its input lasts @duration */
static GstHarness *
start_beside (const Case * c, GstElement * source, gint64 duration)
{
  GstHarness *h = g_str_equal (c->element, "vfmetalcompositor")
      ? gst_harness_new_with_padnames (c->element, "sink_%u", "src")
      : gst_harness_new (c->element);
  set_properties (h, c->properties);
  gchar *out = g_strdup_printf ("video/x-raw,format=%s,width=%d,height=%d,"
      "framerate=30/1", c->out_format, c->out_size, c->out_size);
  gst_harness_set_sink_caps_str (h, out);
  set_input_size (h, c, 64);
  g_free (out);
  pts = 0;

  GstElement *bin = gst_object_ref_sink (gst_bin_new (NULL));
  GstPad *in = gst_pad_get_peer (h->srcpad);
  GstPad *to = gst_pad_get_peer (h->sinkpad);
  gst_object_ref_sink (h->element);     /* floating: the bin would take it */
  gst_bin_add_many (GST_BIN (bin), h->element, source, NULL);
  /* The bin unlinks what it takes */
  gst_pad_link (h->srcpad, in);
  gst_pad_link (to, h->sinkpad);
  gst_object_unref (in);
  gst_object_unref (to);
  gst_pad_set_query_function (h->srcpad, input_query);
  input_duration = duration;
  return h;
}

static GstHarness *
start (const Case * c)
{
  return start_beside (c, fake_source (TRUE), -1);
}

static void
stop (GstHarness * h)
{
  GstElement *bin = GST_ELEMENT (gst_object_get_parent (
      GST_OBJECT (h->element)));
  gst_harness_teardown (h);
  gst_object_unref (bin);
  gst_object_unref (bin);
}

/* Pushes one grey frame. Returns the level of the output, -1 when the element
 * failed, -2 when the picture is not one solid grey, -3 on a wrong time. */
static int
push (GstHarness * h, const Case * c, guint8 grey)
{
  GstVideoInfo info;
  gst_video_info_set_format (&info,
      gst_video_format_from_string (c->in_format), in_size, in_size);
  GstBuffer *in = gst_buffer_new_allocate (NULL, info.size, NULL);
  GstVideoFrame f;
  gst_buffer_memset (in, 0, 128, info.size);
  gst_video_frame_map (&f, &info, in, GST_MAP_WRITE);
  if (GST_VIDEO_INFO_IS_YUV (&info)) {
    memset (GST_VIDEO_FRAME_PLANE_DATA (&f, 0), grey,
        GST_VIDEO_FRAME_PLANE_STRIDE (&f, 0) * in_size);
  } else {
    guint8 *p = GST_VIDEO_FRAME_PLANE_DATA (&f, 0);
    for (int i = 0; i < in_size * in_size; i++, p += 4) {
      p[0] = p[1] = p[2] = grey;
      p[3] = 255;
    }
  }
  gst_video_frame_unmap (&f);
  GstClockTime at = pts;
  GST_BUFFER_PTS (in) = at;
  GST_BUFFER_DURATION (in) = FRAME;
  pts += FRAME;
  if (c->extra_caps[0] && !progressive)
    GST_BUFFER_FLAG_SET (in,
        GST_VIDEO_BUFFER_FLAG_INTERLACED | GST_VIDEO_BUFFER_FLAG_TFF);

  if (gst_harness_push (h, in) != GST_FLOW_OK)
    return -1;
  /* The compositor answers from its own thread */
  GstBuffer *out = NULL;
  for (int i = 0; i < 200 && !(out = gst_harness_try_pull (h)); i++)
    g_usleep (5000);
  if (!out)
    return -1;

  gst_video_info_set_format (&info,
      gst_video_format_from_string (c->out_format), c->out_size, c->out_size);
  int level = -2;
  if (gst_video_frame_map (&f, &info, out, GST_MAP_READ)) {
    level = GST_VIDEO_FRAME_COMP_DATA (&f, 0)[0];
    for (guint comp = 0; comp < GST_VIDEO_FRAME_N_COMPONENTS (&f); comp++) {
      int want = level;
      if (comp == 3)
        want = 255;
      else if (comp && GST_VIDEO_INFO_IS_YUV (&info))
        want = 128;
      for (int y = 0; y < GST_VIDEO_FRAME_COMP_HEIGHT (&f, comp); y++)
        for (int x = 0; x < GST_VIDEO_FRAME_COMP_WIDTH (&f, comp); x++) {
          guint8 *data = GST_VIDEO_FRAME_COMP_DATA (&f, comp);
          int got = data[y * GST_VIDEO_FRAME_COMP_STRIDE (&f, comp) +
              x * GST_VIDEO_FRAME_COMP_PSTRIDE (&f, comp)];
          /* RGB and back moves a level by a step or two */
          if (ABS (got - want) > 3 && level != -2) {
            printf ("  component %u at (%d,%d): %d, expected %d\n", comp, x, y,
                got, want);
            level = -2;
          }
        }
    }
    gst_video_frame_unmap (&f);
  }
  /* The aggregator counts frames, the test adds up a rounded duration */
  if (ABS (GST_CLOCK_DIFF (GST_BUFFER_PTS (out), at)) > FRAME / 100)
    level = -3;
  gst_buffer_unref (out);
  return level;
}

static void
run (const Case * c)
{
  GstVideoInfo info;
  gst_video_info_set_format (&info,
      gst_video_format_from_string (c->out_format), 64, 64);
  int black = GST_VIDEO_INFO_IS_YUV (&info) ? 16 : 0;

  printf ("%s\n", c->name);
  gpu_works ();
  app ("DidBecomeActive");

  /* A mixed stream: its progressive frames never see the GPU */
  if (strstr (c->extra_caps, "mixed")) {
    GstHarness *h = start (c);
    push (h, c, 60);
    progressive = TRUE;
    app ("DidEnterBackground");
    gpu_refuses (MTLCommandBufferErrorNotPermitted);
    int first = push (h, c, 160);
    progressive = FALSE;
    int second = push (h, c, 160);
    int third = push (h, c, 160);
    CHECK (first == 160 && second == 160 && third == 160,
        "mixed stream: every frame copied (%d %d %d)", first, second, third);
    stop (h);
    gpu_works ();
    app ("DidBecomeActive");
    return;
  }

  /* Home before the first picture */
  GstHarness *h = start (c);
  log_lines = 0;
  app ("DidEnterBackground");
  gpu_refuses (MTLCommandBufferErrorNotPermitted);
  int before = commits;
  int first = push (h, c, 100), second = push (h, c, 100);
  CHECK (first == black && second == black,
      "refused before the first picture: black (%d %d)", first, second);
  CHECK (commits == before + 1, "nothing committed after the refusal (%d)",
      commits - before);

  /* iOS can still refuse between the two notifications of the return */
  app ("WillEnterForeground");
  first = push (h, c, 100);
  CHECK (first == black, "refused on the way back: repeated (%d)", first);
  gpu_works ();
  app ("DidBecomeActive");
  int live = push (h, c, 100);
  CHECK (live > black + 20, "live after the return (%d)", live);

  /* Three times Home and back in one stream */
  for (int cycle = 1; cycle <= 3; cycle++) {
    guint8 grey = 100 + cycle * 30;
    app ("DidEnterBackground");
    gpu_refuses (MTLCommandBufferErrorNotPermitted);
    before = commits;
    first = push (h, c, grey);
    second = push (h, c, grey);
    int third = push (h, c, grey);
    CHECK (live >= black && first == live && second == live && third == live,
        "cycle %d: the last picture repeated (%d %d %d, was %d)", cycle, first,
        second, third, live);
    CHECK (commits == before + 1, "cycle %d: one refused commit (%d)", cycle,
        commits - before);
    gpu_works ();
    app ("WillEnterForeground");
    first = push (h, c, grey);
    app ("DidBecomeActive");
    CHECK (first > live + 15, "cycle %d: live again (%d)", cycle, first);
    live = first;
  }
  CHECK (log_lines == 8, "two log lines per cycle (%d of 8)", log_lines);

  /* The deinterlacer commits its frame copy after the picture is done */
  if (g_str_equal (c->element, "vfmetaldeinterlace")) {
    app ("DidEnterBackground");
    gpu_refuses (MTLCommandBufferErrorNotPermitted);
    refuse_from++;
    first = push (h, c, 120);
    second = push (h, c, 60);
    CHECK (first > black && first < live && second == first,
        "refused frame copy: the picture is out, then repeated (%d %d)", first,
        second);
    live = first;
    gpu_works ();
    app ("DidBecomeActive");
  }

  /* A source that changes its resolution meanwhile, the output stays */
  if (g_str_equal (c->element, "vfmetalconvertscale")) {
    app ("DidEnterBackground");
    gpu_refuses (MTLCommandBufferErrorNotPermitted);
    first = push (h, c, 100);
    set_input_size (h, c, 48);
    second = push (h, c, 100);
    CHECK (first == live && second == live,
        "new input size: the last picture stays (%d %d, was %d)", first, second,
        live);
    gpu_works ();
    app ("DidBecomeActive");
    first = push (h, c, 100);
    CHECK (first > black && first < live, "new input size: live again (%d)",
        first);
    live = first;

    /* Frames that pass through leave no picture to go back to */
    if (g_str_equal (c->in_format, c->out_format)) {
      set_input_size (h, c, c->out_size);
      push (h, c, 160);
      app ("DidEnterBackground");
      gpu_refuses (MTLCommandBufferErrorNotPermitted);
      set_input_size (h, c, 48);
      first = push (h, c, 160);
      CHECK (first == black, "black after a passthrough, no old picture (%d)",
          first);
      gpu_works ();
      app ("DidBecomeActive");
    }
    set_input_size (h, c, 64);
  }

  /* An effect that is off for a while lets the frames pass through */
  const char *off = g_str_has_prefix (c->properties, "method") ? "method=0"
      : g_str_has_prefix (c->properties, "saturation") ? "saturation=1"
      : g_str_has_prefix (c->properties, "sharpness") ? "sharpness=0"
      : g_str_has_prefix (c->properties, "location") ? "location=" : NULL;
  if (off) {
    set_properties (h, off);
    first = push (h, c, 160);
    push (h, c, 160);
    app ("DidEnterBackground");
    gpu_refuses (MTLCommandBufferErrorNotPermitted);
    set_properties (h, c->properties);
    second = push (h, c, 160);
    CHECK (first == 160 && second == black,
        "effect off, then on in the background: black, no old picture (%d %d)",
        first, second);
    gpu_works ();
    app ("DidBecomeActive");
    live = push (h, c, 100);
  }

  /* An app that iOS lets use the GPU in the background */
  app ("DidEnterBackground");
  first = push (h, c, 220);
  CHECK (first > live, "not refused in the background: live (%d)", first);

  /* Any other error, also in the background */
  gpu_refuses (MTLCommandBufferErrorOutOfMemory);
  first = push (h, c, 100);
  CHECK (first == -1, "another error in the background fails (%d)", first);
  stop (h);

  /* What a refusal does depends on the sources of the pipeline */
  for (int i = 0; i < 4; i++) {
    const char *what[] = { "a file export fails",
      "a file mixed into a live stream repeats", "an HTTP camera repeats",
      "an HTTP file fails" };
    gboolean repeats = i == 1 || i == 2;
    GstElement *source = i < 2 ? fake_source (i == 1)
        : g_object_new (http_src_get_type (), NULL);

    gpu_works ();
    app ("DidBecomeActive");
    h = start_beside (c, source, i == 2 ? -1 : 60 * GST_SECOND);
    first = push (h, c, 100);
    app ("DidEnterBackground");
    gpu_refuses (MTLCommandBufferErrorNotPermitted);
    second = push (h, c, 160);
    CHECK (first > black && second == (repeats ? first : -1), "%s (%d %d)",
        what[i], first, second);
    stop (h);
  }

  /* The same code, but the app is in front */
  gpu_works ();
  app ("DidBecomeActive");
  h = start (c);
  push (h, c, 100);  /* the log line that ends the cycle above */
  gpu_refuses (MTLCommandBufferErrorNotPermitted);
  first = push (h, c, 100);
  CHECK (first == -1, "NotPermitted in the foreground fails (%d)", first);
  gpu_works ();
  stop (h);
}

/* A transparent 8x8 picture for the overlay: the frame stays grey */
static void
write_png (const char *path)
{
  CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB ();
  CGContextRef ctx = CGBitmapContextCreate (NULL, 8, 8, 8, 32, rgb,
      (CGBitmapInfo) kCGImageAlphaPremultipliedLast);
  CGImageRef image = CGBitmapContextCreateImage (ctx);
  CFURLRef url = (__bridge_retained CFURLRef) [NSURL fileURLWithPath:
      [NSString stringWithUTF8String:path]];
  CGImageDestinationRef dst =
      CGImageDestinationCreateWithURL (url, CFSTR ("public.png"), 1, NULL);
  CGImageDestinationAddImage (dst, image, NULL);
  g_assert (CGImageDestinationFinalize (dst));
  CFRelease (dst);
  CFRelease (url);
  CGImageRelease (image);
  CGContextRelease (ctx);
  CGColorSpaceRelease (rgb);
}

int
main (int argc, char **argv)
{
  gst_init (&argc, &argv);
  gst_debug_set_default_threshold (GST_LEVEL_WARNING);
  gst_debug_add_log_function (count_log, NULL, NULL);
  install_fake_gpu ();

  gchar *name = g_strdup_printf ("vfmetal-overlay-%d.png", (int) getpid ());
  gchar *png = g_build_filename (g_get_tmp_dir (), name, NULL);
  write_png (png);
  gchar *overlay = g_strdup_printf ("location=%s", png);

  const char *interlaced = ",interlace-mode=interleaved";
  const Case cases[] = {
    {"compositor BGRA", "vfmetalcompositor", "", "BGRA", "BGRA", 64, ""},
    {"compositor NV12", "vfmetalcompositor", "", "NV12", "NV12", 64, ""},
    {"compositor I420", "vfmetalcompositor", "", "I420", "I420", 64, ""},
    {"convertscale BGRA", "vfmetalconvertscale", "", "BGRA", "BGRA", 32, ""},
    {"convertscale NV12", "vfmetalconvertscale", "", "NV12", "NV12", 32, ""},
    {"convertscale UYVY", "vfmetalconvertscale", "", "NV12", "UYVY", 64, ""},
    {"convertscale YUY2", "vfmetalconvertscale", "", "NV12", "YUY2", 64, ""},
    {"overlay BGRA", "vfmetaloverlay", overlay, "BGRA", "BGRA", 64, ""},
    {"overlay NV12", "vfmetaloverlay", overlay, "NV12", "NV12", 64, ""},
    {"transform BGRA", "vfmetaltransform", "method=1", "BGRA", "BGRA", 64, ""},
    {"transform NV12", "vfmetaltransform", "method=1", "NV12", "NV12", 64, ""},
    {"videofilter BGRA", "vfmetalvideofilter", "saturation=2", "BGRA", "BGRA",
        64, ""},
    {"videofilter BGRA, sharpness", "vfmetalvideofilter", "sharpness=0.5",
        "BGRA", "BGRA", 64, ""},
    {"videofilter NV12", "vfmetalvideofilter", "saturation=2", "NV12", "NV12",
        64, ""},
    {"deinterlace BGRA", "vfmetaldeinterlace", "", "BGRA", "BGRA", 64,
        interlaced},
    {"deinterlace NV12", "vfmetaldeinterlace", "", "NV12", "NV12", 64,
        interlaced},
    {"deinterlace mixed", "vfmetaldeinterlace", "", "NV12", "NV12", 64,
        ",interlace-mode=mixed"},
  };
  for (guint i = 0; i < G_N_ELEMENTS (cases); i++) {
    @autoreleasepool {
      run (&cases[i]);
    }
  }

  unlink (png);
  g_free (overlay);
  g_free (png);
  g_free (name);
  printf (failures ? "=== FAILED: %d ===\n" : "=== PASSED ===\n", failures);
  return failures ? 1 : 0;
}
