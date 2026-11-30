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

#ifndef __VF_METAL_DEVICE_H__
#define __VF_METAL_DEVICE_H__

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <gst/gst.h>

G_BEGIN_DECLS

/* Debug category for shared Metal infrastructure */
GST_DEBUG_CATEGORY_EXTERN (gst_vf_metal_debug);

/* The GstContext type every vfmetal element shares its device under: the
 * first element to reach READY creates the device and posts it, the others
 * find it through the context query or the bin. An application can hand one
 * in with gst_element_set_context () to choose the GPU. */
#define GST_VF_METAL_DEVICE_HANDLE_CONTEXT_TYPE "gst.vfmetal.device.handle"

#define GST_TYPE_VF_METAL_DEVICE (gst_vf_metal_device_get_type ())
G_DECLARE_FINAL_TYPE (GstVfMetalDevice, gst_vf_metal_device,
    GST, VF_METAL_DEVICE, GstObject)

/* A device on the default GPU (the discrete one on a macOS machine that has
 * one), or NULL when there is no Metal device. */
GstVfMetalDevice * gst_vf_metal_device_new (void);

id<MTLDevice> gst_vf_metal_device_get_handle (GstVfMetalDevice * device);

/* For GstElementClass.set_context (): takes the device out of @context into
 * @device unless the element already has one. */
gboolean gst_vf_metal_handle_set_context (GstElement * element,
    GstContext * context, GstVfMetalDevice ** device);

/* Answers a GST_QUERY_CONTEXT for the device context with @device. */
gboolean gst_vf_metal_handle_context_query (GstElement * element,
    GstQuery * query, GstVfMetalDevice * device);

/* Fills @device from the neighbours, the application or, failing both, a new
 * device that is then posted for the others. TRUE when @device is set. */
gboolean gst_vf_metal_ensure_device (GstElement * element,
    GstVfMetalDevice ** device);

G_END_DECLS

#endif /* __VF_METAL_DEVICE_H__ */
