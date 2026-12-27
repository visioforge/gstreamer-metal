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

#ifndef __VF_METAL_BACKGROUND_H__
#define __VF_METAL_BACKGROUND_H__

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <gst/gst.h>

/* iOS does not run a command buffer that an app commits in the background:
 * it ends with MTLCommandBufferErrorNotPermitted. An element that gets this
 * answer in a live pipeline gives out its last picture again instead of
 * failing, and nothing is committed until the app returns: Apple asks an app
 * to stop. In a pipeline that is not live the refusal stays an error: a file
 * export must not finish with one picture in all of its frames. */

typedef enum {
    VF_METAL_COMMIT_DONE,
    /* Refused because the app is in the background: repeat the last picture */
    VF_METAL_COMMIT_REFUSED,
    /* Any other failure, already logged */
    VF_METAL_COMMIT_FAILED
} VfMetalCommitResult;

/* Starts to follow the app going to the background and back. Called once,
 * from the plugin's registration. */
void vf_metal_background_init (void);

/* YES from the first refused command buffer until the app returns: commit
 * nothing, repeat the last picture. */
BOOL vf_metal_background_refused (void);

/* After a refusal: YES when the pipeline of @element has a live source or plays
 * an endless network stream, and @element repeats its last picture; NO, with
 * the error logged, when it has to fail. */
BOOL vf_metal_background_may_repeat (GstElement *element);

/* Commits, waits for the end and tells a refusal from a failure. */
VfMetalCommitResult vf_metal_commit_and_wait (id<MTLCommandBuffer> buffer);

#endif /* __VF_METAL_BACKGROUND_H__ */
