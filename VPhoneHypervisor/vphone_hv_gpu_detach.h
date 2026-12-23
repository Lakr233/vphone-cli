#pragma once

#import <Foundation/Foundation.h>

/* Lets the framework take guest pages away from a buffer or heap that is still referenced.
 *
 * The guest gives graphics memory back with "discard" followed by "unmap", and then uses the
 * pages for something else. In process, the framework answers the discard by dropping its own
 * reference to the MTLBuffer. A linear texture made on that buffer keeps the buffer, and with it
 * a writable, GPU-wired mapping of the pages. The next draw into that texture overwrites memory
 * that now holds guest code, heap or kernel data.
 *
 * The framework has resources that do this correctly: they call -detachBacking on discard and
 * -replaceBackingWithRanges:readOnly: on the next use, so every texture on the buffer follows.
 * It uses them if the task supports them. The task of its GPU service process does; PGLocalTask,
 * the one we run in process, lacks -addressRangesForVirtualPage:length:readOnly: (the base class
 * aborts) and answers no. We add that method and the three answers.
 *
 * Changes nothing and returns false, with the cause in *why, if the GPU cannot detach, if the
 * framework brings its own method, or if any class, method, signature or variable that we rely
 * on is not the one we know. */
bool vphone_pg_enable_detach(Class localTask, id device, const char **why);

/* Makes -discard of a framework resource wait until the memory in this instance variable is
 * really detached. Part of the above, separate for its test. */
bool vphone_pg_finish_detach_on_discard(Class resource, const char *backing);

/* The log line for both cases in which the guest is not protected, with the chip and macOS version. */
void vphone_pg_warn_stays_mapped(const char *why);
