#pragma once
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif
#ifdef _WIN32
#define BVR_PUBLIC __declspec(dllexport)
#else
#define BVR_PUBLIC __attribute__((visibility("default")))
#endif

// One owner per run. Strings are UTF-8. Input is copied synchronously;
// returned buffers belong to the handle until its next operation.
typedef struct BVRAgent BVRAgent;
enum BVRAction {
  BVR_INVALID = -1, BVR_MODEL = 0, BVR_TOOL = 1, BVR_ASK = 2,
  BVR_FINISH = 3, BVR_UNAVAILABLE = 4, BVR_TIMEOUT = 5
};
BVR_PUBLIC BVRAgent *bvr_create(double seconds);
BVR_PUBLIC void bvr_destroy(BVRAgent *);
BVR_PUBLIC const char *bvr_instructions(void);
BVR_PUBLIC const char *bvr_function_rule(void);
BVR_PUBLIC int bvr_disable_thinking(const char *model);
BVR_PUBLIC const char *bvr_request_options(int responses);
BVR_PUBLIC const char *bvr_preview_prefix(void);
BVR_PUBLIC const char *bvr_preview_suffix(void);
BVR_PUBLIC const char *bvr_preview_schema(void);
BVR_PUBLIC const char *bvr_knowledge_tool(int save);
// At most 128 shared RGBA stops, or zero when no faithful fit is possible.
BVR_PUBLIC size_t bvr_curve(const unsigned char *rgba, size_t count, unsigned *indices);
BVR_PUBLIC size_t bvr_estimate(const char *, size_t);
BVR_PUBLIC int bvr_turn(BVRAgent *, int question, const char *text);
BVR_PUBLIC int bvr_offer(BVRAgent *, const char *name);
BVR_PUBLIC int bvr_decide(BVRAgent *, const char *id, const char *name,
                          const char *arguments, const char *text, const char *continuation);
BVR_PUBLIC int bvr_record(BVRAgent *, const char *fields);
BVR_PUBLIC int bvr_phase(const BVRAgent *);
// Import a complete event from a host-side budgeted snapshot (turn 0 = observation).
BVR_PUBLIC int bvr_import_event(BVRAgent *, size_t turn, const char *id, const char *name,
                                const char *arguments, const char *text, const char *continuation,
                                const char *fields);
BVR_PUBLIC const char *bvr_messages(BVRAgent *, int responses, const char *context, const char *images);
#ifdef __cplusplus
}
#endif

/*
MIT License

Copyright (c) 2026 Computer Graphics and Visualization Group, University of
 Duisburg-Essen

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
 */
