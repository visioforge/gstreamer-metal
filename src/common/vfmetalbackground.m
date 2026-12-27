/* iOS refuses GPU work while the app is in the background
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

#import "vfmetalbackground.h"
#import "vfmetaldevice.h"

#include <stdatomic.h>

#define GST_CAT_DEFAULT gst_vf_metal_debug

enum {
    APP_ACTIVE,
    APP_BACKGROUND,
    /* In the background, and iOS has refused a command buffer */
    APP_REFUSED,
    /* Coming to the front: iOS may still refuse for a moment */
    APP_RETURNING
};

static atomic_int app_state = APP_ACTIVE;

/* A refusal was logged, the way back was not yet */
static atomic_bool refusal_logged = false;

static void
follow (NSString *notification, int state)
{
    [[NSNotificationCenter defaultCenter]
        addObserverForName:notification
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification *note) {
                    atomic_store (&app_state, state);
                }];
}

void
vf_metal_background_init (void)
{
    static dispatch_once_t once;
    dispatch_once (&once, ^{
        /* By name: UIKit is not linked, and macOS never posts them */
        follow (@"UIApplicationDidEnterBackgroundNotification",
                APP_BACKGROUND);
        follow (@"UIApplicationWillEnterForegroundNotification",
                APP_RETURNING);
        follow (@"UIApplicationDidBecomeActiveNotification", APP_ACTIVE);
    });
}

BOOL
vf_metal_background_refused (void)
{
    return atomic_load (&app_state) == APP_REFUSED;
}

typedef struct {
    gboolean live;
    gboolean network;
} Sources;

static gboolean
look_at_src_pad (GstElement *source, GstPad *pad, gpointer user_data)
{
    Sources *sources = user_data;
    gboolean live = FALSE;
    GstQuery *query = gst_query_new_latency ();

    if (gst_pad_query (pad, query))
        gst_query_parse_latency (query, &live, NULL, NULL);
    gst_query_unref (query);
    sources->live |= live;
    return !live;
}

static gint
look_at_source (gconstpointer item, gconstpointer user_data)
{
    GstElement *element = g_value_get_object (item);
    Sources *sources = (Sources *) user_data;

    if (GST_OBJECT_FLAG_IS_SET (element, GST_ELEMENT_FLAG_SOURCE)) {
        gst_element_foreach_src_pad (element, look_at_src_pad, sources);
        if (GST_IS_URI_HANDLER (element)) {
            gchar *uri = gst_uri_handler_get_uri (GST_URI_HANDLER (element));
            if (uri && !gst_uri_has_protocol (uri, "file") &&
                !gst_uri_has_protocol (uri, "appsrc") &&
                !gst_uri_has_protocol (uri, "data"))
                sources->network = TRUE;
            g_free (uri);
        }
    }
    return sources->live ? 0 : 1;       /* 0 ends the search */
}

/* FALSE, and so the end of the walk, for an input that has a duration */
static gboolean
has_no_duration (GstElement *element, GstPad *pad, gpointer user_data)
{
    gint64 duration = -1;

    return !gst_pad_peer_query_duration (pad, GST_FORMAT_TIME, &duration) ||
        duration <= 0;
}

BOOL
vf_metal_background_may_repeat (GstElement *element)
{
    Sources sources = { FALSE, FALSE };
    GstObject *top = gst_object_ref (element), *parent;

    /* The whole pipeline: a file or a picture mixed into a live stream must
     * not stop it */
    while ((parent = gst_object_get_parent (top))) {
        gst_object_unref (top);
        top = parent;
    }
    if (GST_IS_BIN (top)) {
        GValue found = G_VALUE_INIT;
        GstIterator *it = gst_bin_iterate_recurse (GST_BIN (top));
        if (gst_iterator_find_custom (it, look_at_source, &found, &sources))
            g_value_unset (&found);
        gst_iterator_free (it);
    }
    gst_object_unref (top);

    /* HTTP and HLS cameras do not call themselves live, but unlike a file
     * they have no duration */
    if (sources.live || (sources.network &&
            gst_element_foreach_sink_pad (element, has_no_duration, NULL)))
        return YES;

    GST_ERROR_OBJECT (element, "iOS refuses GPU work in the background, and "
        "the pipeline is not live: no picture to give out");
    return NO;
}

VfMetalCommitResult
vf_metal_commit_and_wait (id<MTLCommandBuffer> buffer)
{
    int before = atomic_load (&app_state);
    gint64 start = g_get_monotonic_time ();

    [buffer commit];
    [buffer waitUntilCompleted];

    if (buffer.status != MTLCommandBufferStatusError) {
        /* A buffer of another element can end well right after a refusal */
        if (atomic_load (&refusal_logged) && !vf_metal_background_refused () &&
            atomic_exchange (&refusal_logged, false))
            GST_WARNING ("GPU work is accepted again, the picture is live");
        return VF_METAL_COMMIT_DONE;
    }

    NSError *error = buffer.error;

    /* The app can come back while the refused buffer is waited for */
    if ([error.domain isEqualToString:MTLCommandBufferErrorDomain] &&
        error.code == MTLCommandBufferErrorNotPermitted &&
        (before != APP_ACTIVE || atomic_load (&app_state) != APP_ACTIVE)) {
        int expected = APP_BACKGROUND;
        if (atomic_compare_exchange_strong (&app_state, &expected,
                APP_REFUSED) && !atomic_exchange (&refusal_logged, true))
            GST_WARNING ("iOS refuses GPU work in the background, live "
                "pipelines repeat the last picture until the app returns "
                "(%s %ld, after "
                "%" G_GINT64_FORMAT " us): %s", error.domain.UTF8String,
                (long) error.code, g_get_monotonic_time () - start,
                error.localizedDescription.UTF8String);
        return VF_METAL_COMMIT_REFUSED;
    }

    GST_ERROR ("Metal command buffer failed: %s",
               error.localizedDescription.UTF8String);
    return VF_METAL_COMMIT_FAILED;
}
