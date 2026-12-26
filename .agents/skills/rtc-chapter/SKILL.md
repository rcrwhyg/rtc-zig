---
name: rtc-chapter
description: Add or update a runnable rtc-zig CLI lesson. Use for files under src/chapters, lesson registration, chapter-to-course mapping, or platform-specific lesson behavior.
---

# Adding or updating a chapter lesson

Use this skill for runnable lessons dispatched by `src/main.zig`.

## Naming and layout

- Directory: `src/chapters/chNN/`, where `chNN` matches the book
  table-of-contents chapter of the primary topic. Cross-chapter lessons must
  state both topics in their header and use the primary chapter for placement.
- File: lowercase `snake_case`, matching the external sample when one exists in
  `https://github.com/davidapp/rtcbook`.
- Stable registry name: `chNN/file_name_without_zig`.
- Start new lessons from
  `.agents/skills/rtc-chapter/templates/lesson.zig`.

`davidapp/rtcbook` is an external reference only. Read it on GitHub or from a
separate sibling checkout at `../rtcbook`; never copy that repository into
`rtc-zig` or require it at runtime/test time. In lesson comments, write paths as
`davidapp/rtcbook/<path-under-repository-root>`.

Book statements follow `doc/rtcbook/evidence-policy.md`:

- TOC titles can justify a topic label only; they do not prove a book algorithm,
  formula, parameter, or implementation choice.
- Do not write “book uses / book implements / original book algorithm” without
  a registered `book-text` record.
- Lessons without upstream runnable code must be labelled `toc-topic` plus
  `project-original`; lessons based on external code must cite the exact
  `davidapp/rtcbook/...` path.

Before adding a streaming or RTC capability, read
`doc/architecture/rivulet.md`. Rivulet is the strong reference and owner of
production behaviour; this repository keeps teaching kernels and verification
assets.

- Classify the lesson as `teaching-only`, `rivulet-backed` (only after a
  published pinned package exists), or `upstream-candidate` in the relevant
  roadmap/chapter record.
- Keep a teaching implementation small enough to expose one mechanism, with
  independent vectors or malformed-input tests. Do not grow it into a second
  production stack or claim complete RFC coverage.
- Do not copy, vendor or import Rivulet private paths. Current builds have no
  Rivulet dependency; future use must go through the approved narrow adapter
  and public package. A missing Rivulet capability should first become a minimal
  repro, vector or upstream candidate.

Keep `run` small. Put reusable logic in the appropriate library module and test
it there.

GUI work is optional and follows `doc/architecture/gui.md`. A lesson remains
CLI-first; when a GUI view is added, put typed operations/state in a headless
model shared by both views. Do not import UI framework or platform-window types
into lesson/core modules, do not parse CLI text from the GUI, and do not add a
GUI dependency or change the default build before the relevant G0 gate is
approved. Label unimplemented GUI work as `planned`, not ready.

## Registration

Add a `Lesson` entry to `src/chapters/registry.zig`:

```zig
.{
    .name = "ch07/31_example",
    .title = "Short description",
    .run = @import("ch07/example.zig").run,
},
```

Never change an already documented lesson name without updating all references.

## Lesson contract

```zig
const Context = @import("../context.zig").Context;

pub fn run(ctx: Context) !void {
    // Use ctx.stdout, ctx.gpa, ctx.arena and ctx.io.
}
```

- Use `ctx.gpa` for temporary allocations and `ctx.arena` only for
  process-lifetime data.
- Pass `ctx.io` to blocking APIs.
- Return errors instead of calling `std.process.exit`.
- Do not create a second stdout writer.
- Keep normal output stable and ASCII-oriented.
- For files or media output, accept an explicit output path when practical.
- Platform-unavailable lessons should print a short reason and return normally
  when that is the established lesson convention; they must still compile.

## Tests and validation

- Test pure helper logic next to the implementation or in the lesson file.
- Do not require a terminal or real hardware in unit tests.
- Use `testdata/` or synthesized bytes, never an external `rtcbook` checkout at
  test time.
- Run:

```sh
zig build verify
zig build run -- run <lesson-name>
```

On non-Windows hosts, also run a platform-unavailable lesson touched by the
change to confirm it exits cleanly.

## Documentation

Update:

- `doc/rtcbook/chapter-map.md` and `doc/rtcbook/evidence-policy.md` when a
  lesson maps to an external reference, a TOC topic, or changes provenance;
- `doc/status.md` when course count, platform behavior or stage completion
  changes;
- `doc/setup.md` when adding a course or changing the expected lesson list;
- `README.md` when the registered lesson count, test count or completion status
  changes;
- `doc/roadmap.md` when a planned milestone closes or a new gap appears;
- `doc/architecture/rivulet.md` when a lesson changes capability ownership or
  crosses the teaching/production boundary;
- the relevant file under `doc/rfc/` when protocol behavior changes.
