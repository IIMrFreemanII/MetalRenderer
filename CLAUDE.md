## Rendering runs

Check rendering offscreen with the `offscreen` skill (`.claude/skills/offscreen`). Benchmark runs (`METALRENDERER_BENCH`) have no window and don't take the focus. Never launch the app without `METALRENDERER_BENCH`, or with `METALRENDERER_WINDOW=1`, unless the user asks: they work on this Mac while you iterate.

## Driving a running app

Change a running app's scene and state with the `app-control` skill (`.claude/skills/app-control`): typed tools
(`place_object`, `move_object`, `remove_objects`, `set_camera`, …) for single edits, Swift scripts for the rest, both
through the `metalrenderer` MCP server (`.mcp.json`) or `Tools/script.py`; a script written again and again becomes a
typed tool. Never in the user's window unasked: a headless app (`METALRENDERER_BENCH=serve`), quit when done.

## Source layout

The code is in modules (README, "Source layout"): `Sources/EngineCore` (what every module shares, knowing no scene or
renderer); the systems `Sources/Plants`, `Physics`, `Characters`, `Effects`, `Materials`, `Buildings`, `Landscape`;
`Sources/MetalRenderer` (the engine: the scene, the renderer, and each system's part of them); `Sources/Editors` (the
window, the panels, every editor's UI); and `Sources/Game` (the demo scenes, their looks and benchmark modes). Each is
in a folder per feature: a system's data and algorithms in its module, what touches `Scene`, `Renderer` or
`SceneBuffers` (a `Scene+Feature.swift`, a `Renderer+Feature.swift`) in the engine's folder of that feature, an
editor's UI in the editors', a demo scene's builder in the game (registered in `GameScenes.scenes()`), a test in the
matching folder of `Tests/MetalRendererTests`. The engine never names a game scene (it asks the scene's
`SceneDefinition`) and never calls an editor. A per-element helper a frame's loop calls from another module is an
`@inlinable package` free function on plain types (`Tools/perf/hotcalls.py` finds the ones that aren't); build release
with `Tools/release.sh`, which rebuilds the modules above an `@inlinable` body that changed; keep each module's imports
to its dependencies (`Tools/modules/imports.py --check`). Find the package's files with `SourceTree`, never by counting
folders up from `#filePath`. The dev build hot-reloads saved shaders, `Sources/Game` and the scene's files (README, "Hot
reload"; `DevReload`): the engine reaches the game only through what `GameScenes.register()` registers, so keep it that
way, or a game reload can't replace it.

## New features

Plan and build them with the `data-oriented` skill (`.claude/skills/data-oriented`): what runs every frame over many
things is written in the fast subset of Swift and proven with a profile and `Tools/perf/hotcalls.py`; the rest stays
plain Swift.

## Build and test

Tests run through `python3 Tools/test.py`, in parallel: the whole suite is `python3 Tools/test.py`, the related
tests `python3 Tools/test.py <Target>` or `<Target>.<Class> …`, golden images are re-recorded with
`RECORD_SNAPSHOTS=1 python3 Tools/test.py <the tests>`. It builds in `.build-dev` with the dev build's flags and runs
`Tools/modules/inlinable.py` first (both in `Tools/test.json`). `Tools/test.py` is MetalGraphics' runner, kept identical
to `../MetalGraphics/Tools/test.py` by that repo's `Tools/test-consumers.py`, so it is copied, never edited.
`Tools/build.sh test --filter <Target>.<Class>` remains for a single class. MetalRenderer has no preferences-suite
variable, so the classes that write `UserDefaults.standard` run together in one process (`together` in `Tools/test.json`);
tests with wall-clock bounds (`CarTests`, `PainterUnwrapTests`, `RealismTests`) run alone after the parallel shards
(`alone`): with every core busy they fail. A new test that times itself goes there too.

Run what a change can break: the test classes in the feature's folder of `Tests/MetalRendererTests`
(`python3 Tools/test.py MetalRendererTests.<Class> …`, a class per file there; a prefix such as
`MetalRendererTests.Car` selects every class starting with it), plus those of the modules that
use the changed code. The whole suite once before finishing a feature. A live check (the
`offscreen` skill, a headless app through `app-control`) only for a visual change or what the
tests cannot reach. A new test is run against the old code (red, then green) only when the bug
is subtle. There is no CI: name in the summary what was not run.

The `metalrenderer` MCP server does not speak the automation contract (`launch`, `command`,
`inspect`, `perf`, `audit`) that MetalGraphics' `Tools/coverage.py` drives, so this project has no
coverage check yet; a new user action still gets its typed tool or script command, a line in the
`app-control` skill and a test.

## Delegation

Work beyond a small edit is planned in the main session and implemented by the `implementer-fast` (Haiku) and
`implementer` (Sonnet) agents (`.claude/agents`), following the `delegate` skill (`.claude/skills/delegate`): a plan
in `.claude/plans/` with a tier and owned files per step, steps with no file in common in parallel, each diff reviewed
and sent back at most twice. The main session keeps shaders, hot loops, scene switching and cross-module design;
implementers never commit.

## Shaders

Write, review, debug or port Metal with the `metal-shaders` skill (`.claude/skills/metal-shaders`): where a kernel
goes, its struct in `GPUTypes.swift` and `Shaders/Types.metal`, its binding and dispatch, and a compile check of every
shader library without the app (`.claude/skills/metal-shaders/scripts/check_shader.sh --repo`). Speed is the
`performance` skill's.

## Scenes and switching

A new scene, a system a scene carries, or anything a scene load builds or resets follows the `scene-switching` skill
(`.claude/skills/scene-switching`): per-scene state on the scene or `SceneSession`, simulations from the scene's zero,
GPU work in the frame's order, and `scripts/switches.py` passing before it is done.

## graphify

This project has a knowledge graph at graphify-out/ with god nodes, community structure, and cross-file relationships.

Rules:
- For codebase questions, first run `graphify query "<question>"` when graphify-out/graph.json exists. Use `graphify path "<A>" "<B>"` for relationships and `graphify explain "<concept>"` for focused concepts. These return a scoped subgraph, usually much smaller than GRAPH_REPORT.md or raw grep output.
- graphify-out/ is committed, so a checkout has the graph as of its last commit; refresh it with `graphify update .` on a branch whose code has moved. When graphify-out/graph.json is missing, build it with the `code-graph` skill (`.claude/skills/code-graph/scripts/ensure-graph.sh`, which runs `graphify update .`), then query. Don't skip the graph for grep.
- If graphify-out/wiki/index.md exists, use it for broad navigation instead of raw source browsing.
- Read graphify-out/GRAPH_REPORT.md only for broad architecture review or when query/path/explain do not surface enough context.
- After modifying code, run `graphify update .` to keep the graph current (AST-only, no API cost).

## Handoff notes

Status and next steps of work moved between Macs are in `.claude/notes/` (for example
`metal-tracer-handoff.md`: the Metal-only tracer, to continue on the M4 Max; `terrain-editor-handoff.md` and
`water-handoff.md` for this branch's terrain and water). Read the one for your branch first.
