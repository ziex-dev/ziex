// Parses queries on the host and writes them as C constants, so nothing parses them at run time.
// Built with tree-sitter's own sources, as `TSQuery` is private to `query.c`.
#include "lib.c"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// These catch a field that an upgrade adds and the code below doesn't write.
typedef Array(char) AnyArray;
_Static_assert(sizeof(struct TSQuery) == 13 * sizeof(AnyArray) + 2 * sizeof(void *), "TSQuery changed: update precompile.c");
_Static_assert(sizeof(QueryStep) == 20, "QueryStep changed: update precompile.c");
_Static_assert(sizeof(QueryPattern) == 28, "QueryPattern changed: update precompile.c");
_Static_assert(sizeof(PatternEntry) == 6, "PatternEntry changed: update precompile.c");
_Static_assert(sizeof(StepOffset) == 8, "StepOffset changed: update precompile.c");
_Static_assert(sizeof(TSQueryPredicateStep) == 8, "TSQueryPredicateStep changed: update precompile.c");

static FILE *out;

static void fail(const char *name, const char *what) {
  fprintf(stderr, "%s: %s\n", name, what);
  exit(1);
}

// An array's constant, then `ref` points a field at it. C has no empty arrays.
#define EACH(name, part, type, array, ...)                                    \
  if ((array).size > 0) {                                                     \
    fprintf(out, "static const %s %s_%s[] = {", type, name, part);            \
    for (uint32_t i = 0; i < (array).size; i++) {                             \
      __typeof__((array).contents) it = &(array).contents[i];                 \
      fprintf(out, __VA_ARGS__);                                              \
    }                                                                         \
    fprintf(out, "};\n");                                                     \
  }

static void ref(const char *field, const char *name, const char *part, uint32_t size) {
  if (size == 0) return;
  fprintf(out, "  .%s = {.contents = (void *)%s_%s, .size = %u, .capacity = %u},\n", field, name, part, size, size);
}

static void step(const char *name, const QueryStep *s) {
  QueryStep copy;
  memset(&copy, 0, sizeof(copy));
  fprintf(out, "{");
#define FIELD(f) copy.f = s->f; if (s->f) fprintf(out, "." #f "=%u,", (unsigned)s->f)
  FIELD(symbol);
  FIELD(supertype_symbol);
  FIELD(field);
  FIELD(depth);
  FIELD(alternative_index);
  FIELD(negated_field_list_id);
  FIELD(is_named);
  FIELD(is_immediate);
  FIELD(is_last_child);
  FIELD(is_pass_through);
  FIELD(is_dead_end);
  FIELD(is_inside_alternation);
  FIELD(contains_captures);
  FIELD(root_pattern_guaranteed);
  FIELD(parent_pattern_guaranteed);
  FIELD(is_missing);
  FIELD(alternative_is_skip);
#undef FIELD
  fprintf(out, ".capture_ids={");
  for (int i = 0; i < MAX_STEP_CAPTURE_COUNT; i++) {
    copy.capture_ids[i] = s->capture_ids[i];
    fprintf(out, "%u,", s->capture_ids[i]);
  }
  fprintf(out, "}},\n");
  // A new flag fits in spare bits, where the size doesn't show it.
  if (memcmp(&copy, s, sizeof(copy)) != 0) fail(name, "QueryStep has a field precompile.c doesn't write");
}

void precompile_open(const char *path) {
  out = fopen(path, "w");
  if (!out) fail(path, "can't write");
}

void precompile_text(const char *text, size_t len) {
  fwrite(text, 1, len, out);
}

void precompile_close(void) {
  if (fclose(out) != 0) fail("precompile", "can't write");
}

// Defines `const TSQuery *zx_query_<grammar>_<kind>(void)`.
void precompile_query(const char *grammar, const char *kind, const TSLanguage *language, const char *source, uint32_t len) {
  char name[128];
  snprintf(name, sizeof(name), "%s_%s", grammar, kind);
  uint32_t at = 0;
  TSQueryError err = TSQueryErrorNone;
  TSQuery *q = ts_query_new(language, source, len, &at, &err);
  if (!q) {
    fprintf(stderr, "%s: query error %d near: %.60s\n", name, (int)err, source + at);
    exit(1);
  }

  EACH(name, "capture_chars", "char", q->captures.characters, "%d,", *it);
  EACH(name, "capture_slices", "Slice", q->captures.slices, "{%u,%u},", it->offset, it->length);
  EACH(name, "value_chars", "char", q->predicate_values.characters, "%d,", *it);
  EACH(name, "value_slices", "Slice", q->predicate_values.slices, "{%u,%u},", it->offset, it->length);
  for (uint32_t p = 0; p < q->capture_quantifiers.size; p++) {
    char part[32];
    snprintf(part, sizeof(part), "quantifiers_%u", p);
    EACH(name, part, "uint8_t", q->capture_quantifiers.contents[p], "%u,", *it);
  }
  if (q->capture_quantifiers.size > 0) {
    fprintf(out, "static const CaptureQuantifiers %s_quantifiers[] = {\n", name);
    for (uint32_t p = 0; p < q->capture_quantifiers.size; p++) {
      uint32_t size = q->capture_quantifiers.contents[p].size;
      if (size > 0) fprintf(out, "{.contents = (void *)%s_quantifiers_%u, .size = %u, .capacity = %u},\n", name, p, size, size);
      else fprintf(out, "{0},\n");
    }
    fprintf(out, "};\n");
  }
  if (q->steps.size > 0) {
    fprintf(out, "static const QueryStep %s_steps[] = {\n", name);
    for (uint32_t i = 0; i < q->steps.size; i++) step(name, &q->steps.contents[i]);
    fprintf(out, "};\n");
  }
  EACH(name, "pattern_map", "PatternEntry", q->pattern_map, "{%u,%u,%d},", it->step_index, it->pattern_index, it->is_rooted);
  EACH(name, "predicate_steps", "TSQueryPredicateStep", q->predicate_steps, "{%d,%u},", (int)it->type, it->value_id);
  EACH(name, "patterns", "QueryPattern", q->patterns, "{{%u,%u},{%u,%u},%u,%u,%d},", it->steps.offset, it->steps.length,
       it->predicate_steps.offset, it->predicate_steps.length, it->start_byte, it->end_byte, it->is_non_local);
  EACH(name, "step_offsets", "StepOffset", q->step_offsets, "{%u,%u},", it->byte_offset, it->step_index);
  EACH(name, "negated_fields", "TSFieldId", q->negated_fields, "%u,", *it);
  EACH(name, "repeat_symbols", "TSSymbol", q->repeat_symbols_with_rootless_patterns, "%u,", *it);

  fprintf(out, "extern const TSLanguage *tree_sitter_%s(void);\n", grammar);
  fprintf(out, "const TSQuery *zx_query_%s(void);\n", name);
  fprintf(out, "const TSQuery *zx_query_%s(void) {\n  static TSQuery query = {\n", name);
  ref("captures.characters", name, "capture_chars", q->captures.characters.size);
  ref("captures.slices", name, "capture_slices", q->captures.slices.size);
  ref("predicate_values.characters", name, "value_chars", q->predicate_values.characters.size);
  ref("predicate_values.slices", name, "value_slices", q->predicate_values.slices.size);
  ref("capture_quantifiers", name, "quantifiers", q->capture_quantifiers.size);
  ref("steps", name, "steps", q->steps.size);
  ref("pattern_map", name, "pattern_map", q->pattern_map.size);
  ref("predicate_steps", name, "predicate_steps", q->predicate_steps.size);
  ref("patterns", name, "patterns", q->patterns.size);
  ref("step_offsets", name, "step_offsets", q->step_offsets.size);
  ref("negated_fields", name, "negated_fields", q->negated_fields.size);
  // `string_buffer` is the parser's scratch space.
  ref("repeat_symbols_with_rootless_patterns", name, "repeat_symbols", q->repeat_symbols_with_rootless_patterns.size);
  fprintf(out, "  .wildcard_root_pattern_count = %u,\n  };\n", q->wildcard_root_pattern_count);
  fprintf(out, "  query.language = tree_sitter_%s();\n  return &query;\n}\n\n", grammar);
  ts_query_delete(q);
}
