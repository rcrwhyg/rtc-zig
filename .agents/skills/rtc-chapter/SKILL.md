---
name: rtc-chapter
description: Add or update a runnable rtc-zig CLI lesson. Use for files under src/chapters, lesson registration, chapter-to-course mapping, or platform-specific lesson behavior.
---

# Adding or updating a chapter lesson

Use this skill for runnable lessons dispatched by `src/main.zig`.

## Naming and layout

- Directory: `src/chapters/chNN/`.
- File: lowercase `snake_case`, matching the external sample when one exists in
  `https://github.com/davidapp/rtcbook`.
- Stable registry name: `chNN/file_name_without_zig`.
- Start new lessons from
  `.agents/skills/rtc-chapter/templates/lesson.zig`.

`davidapp/rtcbook` is an external reference only. Read it on GitHub or from a
separate sibling checkout at `../rtcbook`; never copy that repository into
`rtc-zig` or require it at runtime/test time. In lesson comments, write paths as
`davidapp/rtcbook/<path-under-repository-root>`.

Keep `run` small. Put reusable logic in the appropriate library module and test
it there.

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

- `doc/rtcbook/chapter-map.md` when the lesson maps to the book or reference repository;
- `doc/status.md` when course count, platform behavior or stage completion
  changes;
- `doc/setup.md` when adding a course or changing the expected lesson list;
- `README.md` when the registered lesson count, test count or completion status
  changes;
- `doc/roadmap.md` when a planned milestone closes or a new gap appears;
- the relevant file under `doc/rfc/` when protocol behavior changes.
