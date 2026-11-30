/* GStreamer Metal deinterlace element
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

#ifndef __GST_VF_METAL_DEINTERLACE_H__
#define __GST_VF_METAL_DEINTERLACE_H__

#include <gst/gst.h>
#include <gst/video/video.h>
#include "vfmetaldevice.h"
#include <gst/video/gstvideofilter.h>

G_BEGIN_DECLS

#define GST_TYPE_VF_METAL_DEINTERLACE (gst_vf_metal_deinterlace_get_type())
G_DECLARE_FINAL_TYPE (GstVfMetalDeinterlace, gst_vf_metal_deinterlace,
    GST, VF_METAL_DEINTERLACE, GstVideoFilter)

struct _GstVfMetalDeinterlace
{
  GstVideoFilter videofilter;

  /* The properties as last written; committed to the fields below in one
   * step when the write's notifications are dispatched, so a batch (one
   * g_object_set () or a freeze/thaw) is never seen half-applied. */
  gint pending_method;
  gint pending_field_layout;
  gdouble pending_motion_threshold;

  /* The committed properties, what the streaming thread reads */
  gint method;              /* 0=bob, 1=weave, 2=linear, 3=greedyh */
  gint field_layout;        /* 0=auto, 1=top-first, 2=bottom-first */
  gdouble motion_threshold; /* for greedyh, [0, 1] */

  /* Metal rendering engine */
  void *renderer;

  /* The device the renderer was built on, shared through GstContext */
  GstVfMetalDevice *device;
};

GST_ELEMENT_REGISTER_DECLARE (vfmetaldeinterlace);

G_END_DECLS

#endif /* __GST_VF_METAL_DEINTERLACE_H__ */
