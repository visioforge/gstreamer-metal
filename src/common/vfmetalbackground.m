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
#include <gst/base/gstaggregator.h>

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

BOOL
vf_metal_background_may_repeat (GstElement *element)
{
    gboolean live = FALSE;

    if (GST_IS_AGGREGATOR (element)) {
        live = GST_CLOCK_TIME_IS_VALID (
            gst_aggregator_get_latency (GST_AGGREGATOR (element)));
    } else {
        GstPad *sink = gst_element_get_static_pad (element, "sink");
        GstQuery *query = gst_query_new_latency ();
        if (gst_pad_peer_query (sink, query))
            gst_query_parse_latency (query, &live, NULL, NULL);
        gst_query_unref (query);
        gst_object_unref (sink);
    }

    if (!live)
        GST_ERROR_OBJECT (element, "iOS refuses GPU work in the background, "
            "and the pipeline is not live: no picture to give out");
    return live;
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
