/* vfmetal elements share one Metal device through GstContext: in a
 * pipeline the first element to reach READY creates it and posts it once,
 * the others take it from their neighbours; a context the application sets
 * on the pipeline is used instead of a new device.
 *
 * Exit code 0 means every check passed. */

#include <stdio.h>
#include <gst/gst.h>

#define CONTEXT_TYPE "gst.vfmetal.device.handle"

static int failures = 0;

static void
check (const char *what, gboolean ok)
{
  printf ("  %s  %s\n", ok ? "PASS" : "FAIL", what);
  if (!ok)
    failures++;
}

/* Brings @pipeline to READY and counts the device contexts it posted;
 * @posted (if not NULL) receives the last one. */
static guint
ready_and_count (GstElement * pipeline, GstContext ** posted)
{
  GstBus *bus = gst_element_get_bus (pipeline);
  GstMessage *msg;
  guint n = 0;

  if (gst_element_set_state (pipeline, GST_STATE_READY) ==
      GST_STATE_CHANGE_FAILURE)
    printf ("  (READY failed)\n");

  while ((msg = gst_bus_pop_filtered (bus, GST_MESSAGE_HAVE_CONTEXT))) {
    GstContext *context;

    gst_message_parse_have_context (msg, &context);
    if (g_strcmp0 (gst_context_get_context_type (context), CONTEXT_TYPE) == 0) {
      n++;
      if (posted)
        gst_context_replace (posted, context);
    }
    gst_context_unref (context);
    gst_message_unref (msg);
  }
  gst_object_unref (bus);

  return n;
}

static GObject *
device_in (GstContext * context)
{
  const GValue *v = gst_structure_get_value (gst_context_get_structure
      (context), "device");

  return v && G_VALUE_HOLDS_OBJECT (v) ? g_value_get_object (v) : NULL;
}

/* The device @name answers a context query with, the way a neighbour asks
 * it; NULL when it does not answer. */
static GObject *
device_of (GstElement * pipeline, const char *name, const char *pad_name)
{
  GstElement *element = gst_bin_get_by_name (GST_BIN (pipeline), name);
  GstPad *pad = gst_element_get_static_pad (element, pad_name);
  GstQuery *query = gst_query_new_context (CONTEXT_TYPE);
  GObject *device = NULL;

  if (gst_pad_query (pad, query)) {
    GstContext *context;

    gst_query_parse_context (query, &context);
    device = device_in (context);
  }

  gst_query_unref (query);
  gst_object_unref (pad);
  gst_object_unref (element);

  /* The pipeline keeps the device alive while the caller compares it */
  return device;
}

#define PIPELINE "videotestsrc ! vfmetaltransform name=a ! " \
    "vfmetaldeinterlace name=b ! vfmetalcompositor name=c ! fakesink"

int
main (int argc, char **argv)
{
  gst_init (&argc, &argv);

  /* One device for the whole pipeline, posted once */
  GstElement *p1 = gst_parse_launch (PIPELINE, NULL);
  GstContext *posted = NULL;
  guint n = ready_and_count (p1, &posted);
  check ("the pipeline posts exactly one device context", n == 1);

  GObject *da = device_of (p1, "a", "src");
  GObject *db = device_of (p1, "b", "src");
  GObject *dc = device_of (p1, "c", "src");
  check ("every element answers with a device", da && db && dc);
  check ("all three elements share it", da && da == db && db == dc);
  check ("it is the device that was posted",
      posted && da == device_in (posted));

  /* A context the application sets is used, and no new device is made */
  GstElement *p2 = gst_parse_launch (PIPELINE, NULL);
  if (posted)
    gst_element_set_context (p2, posted);
  n = ready_and_count (p2, NULL);
  check ("with a context set, no device context is posted", n == 0);
  check ("the elements use the application's device",
      posted && device_of (p2, "a", "src") == device_in (posted) &&
      device_of (p2, "c", "src") == device_in (posted));

  /* Back to NULL and READY again: the same device, nothing posted */
  gst_element_set_state (p1, GST_STATE_NULL);
  n = ready_and_count (p1, NULL);
  check ("a second READY keeps the device and posts nothing",
      n == 0 && da && device_of (p1, "b", "src") == da);

  gst_element_set_state (p1, GST_STATE_NULL);
  gst_element_set_state (p2, GST_STATE_NULL);
  gst_object_unref (p1);
  gst_object_unref (p2);
  if (posted)
    gst_context_unref (posted);

  printf ("%s\n", failures ? "FAILED" : "OK");
  return failures ? 1 : 0;
}
