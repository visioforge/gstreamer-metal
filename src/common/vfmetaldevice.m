/* Shared Metal device management
 *
 * Copyright (C) 2026 Roman Miniailov
 * Author: Roman Miniailov <miniailovr@gmail.com>
 *
 * This library is free software; you can redistribute it and/or
 * modify it under the terms of the GNU Library General Public
 * License as published by the Free Software Foundation; either
 * version 2 of the License, or (at your option) any later version.
 *
 * This library is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
 * Library General Public License for more details.
 *
 * You should have received a copy of the GNU Library General Public
 * License along with this library; if not, write to the
 * Free Software Foundation, Inc., 51 Franklin St, Fifth Floor,
 * Boston, MA 02110-1301, USA.
 */

#import "vfmetaldevice.h"

GST_DEBUG_CATEGORY (gst_vf_metal_debug);
#define GST_CAT_DEFAULT gst_vf_metal_debug

struct _GstVfMetalDevice
{
  GstObject parent;

  /* id<MTLDevice>, retained: a GObject instance is freed without ARC */
  void *handle;
};

G_DEFINE_TYPE (GstVfMetalDevice, gst_vf_metal_device, GST_TYPE_OBJECT);

static void
gst_vf_metal_device_finalize (GObject * object)
{
  GstVfMetalDevice *self = GST_VF_METAL_DEVICE (object);

  if (self->handle)
    CFRelease (self->handle);

  G_OBJECT_CLASS (gst_vf_metal_device_parent_class)->finalize (object);
}

static void
gst_vf_metal_device_class_init (GstVfMetalDeviceClass * klass)
{
  G_OBJECT_CLASS (klass)->finalize = gst_vf_metal_device_finalize;

  GST_DEBUG_CATEGORY_INIT (gst_vf_metal_debug, "vfmetal", 0,
      "VF Metal shared infrastructure");
}

static void
gst_vf_metal_device_init (GstVfMetalDevice * self)
{
}

GstVfMetalDevice *
gst_vf_metal_device_new (void)
{
  id<MTLDevice> handle = nil;

  @autoreleasepool {
#if TARGET_OS_IPHONE
    handle = MTLCreateSystemDefaultDevice ();
#else
    /* macOS: prefer discrete GPU if available */
    NSArray<id<MTLDevice>> *devices = MTLCopyAllDevices ();
    handle = devices.firstObject;
    for (id<MTLDevice> dev in devices) {
      if (!dev.isLowPower) {
        handle = dev;
        break;
      }
    }
#endif
  }

  /* The class is initialized only here, so the category exists from now on */
  GstVfMetalDevice *self = g_object_new (GST_TYPE_VF_METAL_DEVICE, NULL);
  gst_object_ref_sink (self);

  if (!handle) {
    GST_ERROR_OBJECT (self, "No Metal device available");
    gst_object_unref (self);
    return NULL;
  }

  self->handle = (__bridge_retained void *) handle;
  GST_INFO_OBJECT (self, "Using device '%s'", handle.name.UTF8String);

  return self;
}

id<MTLDevice>
gst_vf_metal_device_get_handle (GstVfMetalDevice * device)
{
  g_return_val_if_fail (GST_IS_VF_METAL_DEVICE (device), nil);

  return (__bridge id<MTLDevice>) device->handle;
}

/* --- GstContext sharing, after gst-libs/gst/d3d12/gstd3d12utils.cpp --- */

static GRecMutex context_lock;

gboolean
gst_vf_metal_handle_set_context (GstElement * element, GstContext * context,
    GstVfMetalDevice ** device)
{
  g_return_val_if_fail (GST_IS_ELEMENT (element), FALSE);
  g_return_val_if_fail (device != NULL, FALSE);

  if (!context || g_strcmp0 (gst_context_get_context_type (context),
          GST_VF_METAL_DEVICE_HANDLE_CONTEXT_TYPE) != 0)
    return FALSE;

  /* A device the element already has is not replaced */
  if (*device)
    return TRUE;

  GstVfMetalDevice *other = NULL;
  if (!gst_structure_get (gst_context_get_structure (context), "device",
          GST_TYPE_VF_METAL_DEVICE, &other, NULL))
    return FALSE;

  GST_DEBUG_OBJECT (element, "Found Metal device context %" GST_PTR_FORMAT,
      other);
  *device = other;

  return TRUE;
}

static GstContext *
context_new (GstVfMetalDevice * device)
{
  GstContext *context =
      gst_context_new (GST_VF_METAL_DEVICE_HANDLE_CONTEXT_TYPE, TRUE);

  gst_structure_set (gst_context_writable_structure (context), "device",
      GST_TYPE_VF_METAL_DEVICE, device, NULL);

  return context;
}

gboolean
gst_vf_metal_handle_context_query (GstElement * element, GstQuery * query,
    GstVfMetalDevice * device)
{
  const gchar *context_type;

  g_return_val_if_fail (GST_IS_ELEMENT (element), FALSE);
  g_return_val_if_fail (GST_IS_QUERY (query), FALSE);

  if (!device)
    return FALSE;

  gst_query_parse_context_type (query, &context_type);
  if (g_strcmp0 (context_type, GST_VF_METAL_DEVICE_HANDLE_CONTEXT_TYPE) != 0)
    return FALSE;

  GstContext *old_context, *context;
  gst_query_parse_context (query, &old_context);
  if (old_context) {
    context = gst_context_copy (old_context);
    gst_structure_set (gst_context_writable_structure (context), "device",
        GST_TYPE_VF_METAL_DEVICE, device, NULL);
  } else {
    context = context_new (device);
  }

  gst_query_set_context (query, context);
  gst_context_unref (context);

  GST_DEBUG_OBJECT (element, "Answered context query with %" GST_PTR_FORMAT,
      device);

  return TRUE;
}

static gboolean
pad_query (const GValue * item, GValue * value, gpointer user_data)
{
  GstPad *pad = g_value_get_object (item);

  if (gst_pad_peer_query (pad, (GstQuery *) user_data)) {
    g_value_set_boolean (value, TRUE);
    return FALSE;
  }

  return TRUE;
}

static gboolean
run_query (GstElement * element, GstQuery * query, GstPadDirection direction)
{
  GValue res = G_VALUE_INIT;
  GstIterator *it = direction == GST_PAD_SRC ?
      gst_element_iterate_src_pads (element) :
      gst_element_iterate_sink_pads (element);

  g_value_init (&res, G_TYPE_BOOLEAN);
  g_value_set_boolean (&res, FALSE);

  while (gst_iterator_fold (it, pad_query, &res, query) == GST_ITERATOR_RESYNC)
    gst_iterator_resync (it);
  gst_iterator_free (it);

  return g_value_get_boolean (&res);
}

static void
run_context_query (GstElement * element, GstVfMetalDevice ** device)
{
  GstQuery *query =
      gst_query_new_context (GST_VF_METAL_DEVICE_HANDLE_CONTEXT_TYPE);
  GstContext *context = NULL;

  /* Downstream first, then upstream; set_context () fills @device */
  if (run_query (element, query, GST_PAD_SRC)) {
    gst_query_parse_context (query, &context);
    if (context)
      gst_element_set_context (element, context);
  }

  if (!*device && run_query (element, query, GST_PAD_SINK)) {
    gst_query_parse_context (query, &context);
    if (context)
      gst_element_set_context (element, context);
  }

  /* Then the application, which can answer from a sync bus handler */
  if (!*device) {
    gst_element_post_message (element,
        gst_message_new_need_context (GST_OBJECT_CAST (element),
            GST_VF_METAL_DEVICE_HANDLE_CONTEXT_TYPE));
  }

  gst_query_unref (query);
}

gboolean
gst_vf_metal_ensure_device (GstElement * element, GstVfMetalDevice ** device)
{
  g_return_val_if_fail (GST_IS_ELEMENT (element), FALSE);
  g_return_val_if_fail (device != NULL, FALSE);

  g_rec_mutex_lock (&context_lock);

  if (!*device)
    run_context_query (element, device);

  if (!*device) {
    *device = gst_vf_metal_device_new ();

    if (*device) {
      GstContext *context = context_new (*device);

      gst_element_set_context (element, context);
      GST_INFO_OBJECT (element, "Posting new Metal device context");
      gst_element_post_message (element,
          gst_message_new_have_context (GST_OBJECT_CAST (element), context));
    }
  }

  g_rec_mutex_unlock (&context_lock);

  return *device != NULL;
}
