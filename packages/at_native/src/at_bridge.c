// osewa's callbacks lend their buffers and strings only for the duration of
// the call, but Dart receives them later through NativeCallable.listener.
// These trampolines copy first; the Dart side frees each copy with free().
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef struct at_bridge {
  void *ctx;
  void (*output)(void *ctx, uint8_t *bytes, size_t len);
  void (*state)(void *ctx, int32_t state, char *detail);
  void (*stats)(void *ctx, uint32_t srtt_us, char *carrier);
  void (*event)(void *ctx, char *json);
} at_bridge;

static char *dup_or_null(const char *s) { return s ? strdup(s) : NULL; }

void at_bridge_output(void *p, const uint8_t *bytes, size_t len) {
  at_bridge *b = p;
  if (!b->output || len == 0) return;
  uint8_t *copy = malloc(len);
  if (!copy) return;
  memcpy(copy, bytes, len);
  b->output(b->ctx, copy, len);
}

void at_bridge_state(void *p, int32_t state, const char *detail) {
  at_bridge *b = p;
  if (b->state) b->state(b->ctx, state, dup_or_null(detail));
}

void at_bridge_stats(void *p, uint32_t srtt_us, const char *carrier) {
  at_bridge *b = p;
  if (b->stats) b->stats(b->ctx, srtt_us, dup_or_null(carrier));
}

void at_bridge_event(void *p, const char *json) {
  at_bridge *b = p;
  if (b->event) b->event(b->ctx, dup_or_null(json));
}
