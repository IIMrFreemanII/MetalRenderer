# MetalRenderer

A minimal real-time ray tracer for macOS and Metal, with dynamic lights and global illumination.
It's built for Apple Silicon with ray-tracing hardware (M3 and later) and Metal 4, and tuned on an M4 Max. (Many numbers
below were measured on an M1 Max, which it ran on until October 2026; they say so.)

* **Dynamic scenes:** objects and lights move every frame. Pick a scene in the settings panel:
  * a small Cornell-style room;
  * a **stress test** building (a warehouse, a factory floor, a parking garage and an office) with up to 2000 props and 16384 lights (see below);
  * a **Night market** street lit by thousands of festoon bulbs, lanterns, windows and neon signs (see "Many lights" below);
  * the glTF **Gallery**;
  * a **Showcase** for each glTF model: the model alone on a set of its own, with volumetric beams, mist, drifting particles, bloom and depth of field (see "Showcase" below);
  * six light demos (see "Light types" below);
  * a **Light lab** of 26 numbered test booths, each one edge case alone, for chasing lighting bugs (see "Light lab" below);
  * a **Misty hall** for the volumetric fog (see "Volumetric fog" below);
  * an **Open valley** for the sky and clouds (see "Sky and clouds" below);
  * a **Forest** of generated trees, bushes, ferns and grass on rolling ground (see "Generated plants" below);
  * a **Crowd**: a square with thousands of walking humanoid robots, skinned on the GPU (see "Animated characters" below);
  * a generated **City**, by day and at night: blocks of procedural buildings with glass windows and rooms behind them (see "Procedural city" below);
  * an **Open world**: hills, forest and cities without end, made around the camera as it moves, under a day that goes through dusk into a moonlit night (see "Open world" below).
* **Glass:** window panes the camera sees through and sees reflections in, and that light passes tinted (see "Glass" below); solid glass that refracts.
* **Light types:** sphere (point) lights, **spot** lights, a **sun** with a sky colour, **rect** area lights and **tube** lights.
  * Every type has soft ray-traced shadows, GGX highlights, the direct-light methods (MegaLights and Sampled) and every GI method.
  * The scene's shaders are specialised for the light types it uses, so a scene with only sphere lights runs the same code as before.
* **Emissive meshes are lights:** any glowing surface (a neon sign, a screen, a glTF emissive texture) is sampled for direct light with shadow rays, one triangle at a time.
* **glTF lights:** `KHR_lights_punctual` point, spot and directional lights load with their models.
* **SDF shapes:** geometry given by signed distance fields, sphere-traced in the boxes Metal's traversal hands to the shader.
  * Primitives (sphere, rounded box, torus, capsule, cylinder, cone), cut, intersected and smoothly blended into one another, a material per node.
  * Meshes baked into distance grids that can be used like any primitive.
  * Glowing shapes are lights, sampled like emissive meshes.
* **Sky and clouds:** a physically based atmosphere, or an HDR environment image, with the sun.
  * The atmosphere has Rayleigh, Mie and ozone, with multiple scattering. It gives blue skies, bright horizons and red sunsets, and the sun light's colour follows it.
  * An image's sun is found and cut out, and the sun light takes its place.
  * In front of either sky there are volumetric clouds, and their shadows drift over the scene.
  * The sky lights everything: camera view, GI, reflections, fog.
  * Cost: 0.2–1 ms per frame, whatever the resolution.
* **Generated plants:** oaks, birches, conifers, dead trees, bushes, ferns and grass, grown bud by bud from a seed as Unreal's Mega Plants grow them (a growth simulation in the light of their own shadow), the whole library in about 21 ms.
  * A tree is an **assembly**: a trunk, limbs and a few hundred to a thousand placed copies of six shared twigs, traced through Metal's multi-level instancing. The forest's 2,500 trees are 29 plants.
  * **Wind** turns every limb and bough about its bone, leans each plant on its own, and leans the grass: each assembly has a posed variant per phase of the wind, refitted every frame.
  * A **season** setting turns the leaves and drops them; leaves let light through. Far plants can be traced as **voxels** (off by default: slower wherever it was measured).
* **Volumetric fog and light:** height fog with drifting noise, plus soft-edged local fog volumes (ground mist, a stage haze, a glow around a lamp).
  * Every light type scatters in it, with ray-traced shadows, so sunlight falls in shafts through windows and spot beams are visible.
  * It is computed in a camera-aligned voxel grid ("froxels"), 8×8 traced pixels by 64 depth slices.
  * Reflections are fogged too.
  * Cost: 0.2–1 ms at 640×400.
  * It matches a per-pixel ray-marched reference within 1.5% (see below).
* **Ray tracing with Metal's acceleration structures:** every ray (camera, shadow, GI, reflection, fog) is a query of Metal's intersector, traversed by the GPU's ray-tracing hardware. Every frame goes through Metal 4 (`Metal4Backend.swift`), whose ray tracing needs an M3 or later: a GPU without it is refused at launch.
  * Each mesh gets a bottom-level structure, built with the scene for fast intersection and compacted; every instance is in one top-level structure.
  * A scene in which nothing moves (`Scene.isStill`: no moving instance, no virtual geometry, no plant in the wind) has its top-level structure built once, with the scene, for tracing. In one that moves it is refitted every frame and rebuilt every 16 frames, or as soon as an instance names another structure (a new virtual-geometry cut, a plant's other variant).
  * The kernels get the scene at buffer 1 as a `TraceScene` argument buffer, one per frame slot (`TraceScene.swift`): the top-level structure by resource ID, virtual geometry's tables, the plants' parts and the wind, the leaf cards' alpha layers with the mesh arrays their test reads, and the `RT_STATS` counters.
  * What the traversal can't decide alone it hands to the shader, through intersection queries: far plants' voxel boxes, SDF shapes and the leaf cards' alpha test. In software ray tracing each hand-over is dear.
  * Until October 2026 the shaders could also walk this project's own two-level BVH, the "custom tracer" (the default then: 19–24% faster than Metal's intersector in the stress test on an M1 Max, slower than its hardware traversal on an M4 Max). It was removed (see "Removing the custom tracer" below); numbers in this file measured on it say so.
* **glTF models:** `.glb` and `.gltf` files load with their node hierarchy and metallic-roughness materials.
  * The **Gallery** scene shows every model in `Assets/` on plinths, two of them on turntables, under 8 moving lights.
  * File > Open… (⌘O) or dropping files on the window adds models to any scene.
  * Textures supported: base colour, metallic-roughness, normal and emissive (normal maps use tangents derived per triangle from the UVs).
  * Scenes load in the background while the old one keeps rendering.
* **Virtual geometry (Nanite-style, on by default):** meshes of 65k+ triangles become level-of-detail DAGs of 128-triangle clusters.
  * Everything is this project's own code: clustering, quadric simplification with locked group borders, seam- and border-aware collapses, and the DAG.
  * Each model is built once (about 7 s per 2M triangles) and cached in `Assets/.metalrenderer-cache/`. No collapse may leave a triangle facing against or across its corners' normals, so coarse levels have no folds (`MeshSimplifier.minFacing`).
  * Every few frames a background thread picks Nanite's cut for each instance: every cluster whose simplification error projects to under 1 traced pixel and whose parent's doesn't.
    * The cut is computed in parallel, tests each group once before its clusters, and skips instances it can prove unchanged. Those are instances that haven't moved, with the camera closer to where it was than any test is to flipping, so a still camera costs nothing.
  * Each instance whose cut changed gets a fresh BLAS over exactly those triangles (`VirtualBLAS.swift`): they are read from the memory-mapped cache, so the OS streams pages from disk (prefetched with `madvise` first), gathered into a buffer, and Metal builds its structure over them on a command queue of its own, so frames never wait behind a build, then compacts it. The virtual instance's descriptor names the new BLAS, and the top-level structure is rebuilt over it (`VirtualTracing.swift`). Triangle buffers are recycled.
  * A cut that changed by under a tenth of its triangles waits, for at most 16 of the worker's passes (`VirtualBLAS.waitShare`, `waitPasses`): every cut is free of cracks, so one a little out of date only has slightly the wrong detail. Moving through the gallery, that is a third of the BLAS builds (see "Hardware ray tracing, MetalFX's denoiser and Metal 4").
  * Rays see one tight structure per model.
  * The gallery's 17.9M triangles trace as a cut of about 0.4M triangles in 60 MB of structures and triangles on an M4 Max, against ~1.5 GB uncompacted at full detail on the M1 Max (see below).
  * Debug views (key 9) show triangles, clusters, groups, DAG levels, projected triangle size and traversal cost, then three of virtual geometry's own: LOD error, Rebuilt and Cracks (see "Geometry debug views"). Freeze LOD (L) keeps the cut chosen for where the camera was, so you can fly up and inspect it.
  * Generated shapes can be virtual too: `Scene.addVirtualMesh` builds a shape's cluster DAG once and caches it under a key, so its instances share it.
  * The **VG lab** scene is virtual geometry's test scene: booths of shapes whose answer is known, and the gallery's models (see "VG lab").
* **Physically based materials:** GGX specular with Smith visibility and Schlick Fresnel for glTF materials and the city's glass, metal and stone; the other generated scenes stay diffuse and unchanged.
  * Direct specular is added by the reflection pass, from one light picked per pixel by its specular light (representative-point sphere lights).
  * Indirect specular comes from a reflection pass: one GGX visible-normal ray per pixel, divided by an analytic specular albedo and denoised.
  * References follow full paths.
* **Texture streaming:** textures are cached at full resolution with full mip chains and live in a sparse heap (budget 1 GB, or as much as all the scene's textures could map, if that is less: the heap counts in full against the app's memory whatever is mapped of it).
  * Primary hits count, per texture, the mip levels they need.
  * The streamer maps and uploads the finest level 1.5% of the samples need and unmaps levels nobody needed lately.
  * The gallery's 2.6 GB of 4K textures need 14 MB from the overview and 46–65 MB close up.
* **Direct light:** ray-traced soft shadows, by one of two methods (the settings panel's Direct light section). **MegaLights** (the default; see "MegaLights" under "Many lights") draws a few lights per pixel from each 16×16 tile's list and the light tree, and traces one shadow ray to each. **Sampled** draws one light per pixel from a world-space light grid and a light table, and traces one shadow ray to it. MegaLights falls back to Sampled above 65,535 lights or with more than 2 suns. The benchmarks' accumulated references trace every light exactly (see "Reference rendering").
* **Sampled lights:** each pixel draws a few candidate lights from a world-space light grid (ReGIR: reservoirs per cell, rebuilt on the GPU every frame from the current lights, so moving and flickering lights cost nothing) and from a power-weighted alias table in O(1), keeps one by resampling, and traces one shadow ray. Nothing is reused between frames or pixels; the denoiser averages it. GI's bounces, the reflections and the fog draw their light samples from the same grid. The cost depends on the resolution, not the light count (see "Many lights" below).
* **Global illumination, two methods** (switch with **M** or in the settings panel):
  * **Radiance cascades (default):** probes on a screen grid trace world-space rays over distance intervals that grow 4× per cascade. The cascades are merged top-down, giving each probe its incoming light without noise.
  * **Path traced:** a 1-sample-per-pixel diffuse path is traced for 1 to 8 bounces. Each bounce samples one light directly (next-event estimation), picked in proportion to its unshadowed light there, and picks up sky light. The result is denoised.
  * Radiance cascades get **multi-bounce** light, and light their ray hits from per-light **light-visibility maps**, so they need no shadow rays.
  * **A lone tree under an open sky** (the plant workshop, `SceneDefinition.cascadeSkyGaps`): a probe ray that leaves its interval with no coarser probe on its own surface asks whether it reaches the sky (one visibility query, no shading) and takes the sky's light if it does, blended out as those probes match. A crown's coarse probes sit on other leaves deeper in, whose rays see little of the sky, so its leaves had come out a third darker than path traced (mid-tones 59/62/40 sRGB against 79/82/54; now 78/81/57; the crown 24.3 → 28.8 dB against the path tracer through MetalFX). Other scenes leave it off and render bit for bit as before: the forest's crowns already matched the path tracer (the backlit view within 1% of it) and the queries cost it 0.8 ms (7.7 → 8.5); the workshop pays 0.04 ms.
* **Light-visibility maps:** each frame, every light traces a 128×128 map of the distance to the nearest geometry in each direction (smaller beyond 16 lights, so all the maps together always cost about as much as 16). The sun's map is orthographic instead, over the scene's bounding sphere. Secondary hits look up their shadowing there: from every light with up to 8 lights, otherwise from 4 lights picked by their unshadowed light. The path tracer can also use these maps for its bounces ("light bounces from light maps"). The sun's map has texels metres wide in a big scene, too coarse to see a wall or a ceiling, so inside the walkable interiors' box (`Scene.interiorBox`, the buildings with rooms) a hit traces one ray toward the sun instead, the map taking over beyond its reach (`giSunVisibility`); there the cascades' intervals also overlap by half (no sunlit outside leaking through walls), their rays move inside their bins every frame with the resolve averaging the frames (no blotches where a small sunlit patch lights a room), and the fog's sky light is occluded by one ray up (`fogSkyAmbient`). Outside the box nothing changes, and costs nothing (rays through a forest's leaves would cost a third of its frame on the M1 Max).
* **Upscaling (optional, macOS 26):** the frame is traced at low resolution with sub-pixel jitter, and MetalFX's denoising scaler (`MTLFXTemporalDenoisedScaler`) takes the raw 1-sample light and returns it denoised, sharper and anti-aliased at up to 3× the resolution, in place of SVGF. It's on by default at 3×. It multiplies the light by an exposure of its own and takes light off what is brighter than its surroundings, the more the higher that exposure, so it has its exposure from the frame's meter, at a low key (`AutoExposure.denoiserKey`) and not its automatic one, which took 10% off the forest (`gilevels`). Its diffuse guide is the albedo with the sun's raw shadow in it, 0.15 as bright where the sun is blocked (`Output.metal` `sunShadowGuide`): MetalFX keeps what its guides show and smooths what they don't, and a shadow is in none of them, so a tree's dappled shade came out one soft blob. The sun's visibility is a clean 0 or 1, so the guide gains no noise; other lights' visibility stays out. MegaLights traces each sun once and writes its visibility for the guide (`FLAG_SUN_VISIBILITY`); under Sampled the guide is flat. Scenes without a sun are unchanged (`hwrtq`, `shadow`: the same scores), and with one the frame's mean brightness moved by at most 1%. Its specular hit distance is how far each pixel's reflection ray went (`Reflections.metal`; 0 where no ray is traced, 10 km for the sky): measured it changed nothing that shows (the gallery in `hwrtq` within 0.02 dB, still, animated and with the camera moving; the glossy floors and the mirror cube of `area`, `tubes` and `showcase` with the camera moving under 1 level RMS), and it stays as the input MetalFX asks for. Its motion vectors move surfaces, not shadows, so a shadow moving over a still floor (a figure walking through the stress office) has no history there and comes through as one shadow ray's speckle. The two shadow rays per local light under MetalFX that thinned it were removed in November 2026 with the direct-light denoiser. Press **U** to cycle through off, 1.5×, 2× and 3×. Off (and on a GPU or system without the MetalFX denoiser) the frame is traced at the output resolution and this project's denoisers below filter it. The custom TAAU upscaler and MetalFX's temporal and spatial scalers were removed in October 2026; the results below still name them where they were measured.
* **Frame interpolation (with upscaling, macOS 26; Rendering > Frame interpolation, `METALRENDERER_GI=interp=off|on|auto`):** MetalFX's frame interpolator (`MTLFXFrameInterpolator`, `FrameInterpolator.swift`) makes the picture halfway between the last frame and this one from both pictures and the traced depth and motion the denoising scaler took. Two pictures are shown per frame, the in-between one first, each held the whole number of display refreshes that half a frame's GPU time takes, so the view moves twice as often and evenly, a frame later than without it. The frame renders them into textures of its own and takes no drawable: once it is done on the GPU, a presenter thread copies them into two drawables and presents them while the next frame renders. (Taken during the frame, the drawables held it up: two of the layer's three were still waiting to be shown, and a 40 ms frame came every 70 ms. Held for half the measured time between frames, the pictures stretched that time until each showed for five refreshes.) **Auto** (the default) interpolates only while a frame's GPU time is over three of the display's refreshes (under 40 fps on a 120 Hz display, back off over 44): a frame of three to four refreshes, shown every four without it, becomes two pictures of two, twice as often and as many frames as before. Elsewhere the rounding to whole refreshes costs frames: the forest path traced at full scale (39 ms a frame) went from 27 uneven frames a second (33 or 42 ms apart) to 40 pictures exactly 25 ms apart, from 20 frames. It never runs offscreen, so benchmarks render as before unless a setting asks for it. The gizmos are drawn over both pictures, not interpolated. On an M4 Max at 640×400 → 1920×1200 it costs 1.21 ms per rendered frame (whole frames: Cornell 2.23 → 3.44 ms, the forest moving 7.00 → 8.21 ms); under Metal 4 it runs in a Metal 3 command buffer between the frame's, as MetalFX's scaler does. `METALRENDERER_BENCH=interp` scores the in-between picture against a frame really rendered at that moment (`Tools/eval/interp.py`; 30 fps interpolated against 60 fps, the camera moving and the animation running): Cornell 41.8 dB against 32.9 for holding the last frame and 32.8 for the next one, the forest 22.5 against 19.2 and 19.1. Two runs' frames at the same moment score 40.4 and 21.4 against each other (their noise differs), so the in-between pictures are as close as the renderer's own frames come. On the display (the app's window, each drawable's `presentedTime`, Metal 3 and Metal 4 alike): the Cornell room with On, 60 frames a second, showed a picture every 8.33 ms in 240 of 240; the forest with Auto every 25.00 ms in 240 of 240.
* **Temporal AA without upscaling (on by default; Rendering > Temporal AA, `METALRENDERER_GI=taa=0` turns it off):** with upscaling off, the rays go through a different sub-pixel place every frame (8 Halton phases), and `taaResolveKernel` (`Shaders/Post.metal`) blends each frame into the last one's result. It finds that result where the pixel's surface was (the trace's motion vectors, the sky by the camera's turn), and clips it to the 3×3 neighbourhood's colour box (YCoCg, mean ± 1.25σ) so what moved or came into view doesn't smear. There is no depth test: a blade or a leaf thinner than a pixel would lose its history in most frames and flicker. The current frame weighs 0.1, up to 0.35 moving 4 pixels a frame, with Karis weights. The tone curve (or the lens) then takes the resolved light, so the auto-exposure meter works at native resolution too. It is off in references and the debug views, and benchmark settings leave it off unless they set it (`METALRENDERER_BENCH=taa` renders it against a supersampled reference). Forest at 1280×800 (M1 Max): 21.0 → 25.5 dB against the supersampled frame, flicker between two still frames 4.9 → 3.2 RMS; cost about 0.2 ms.
* **Blue-noise sampling (on by default, B):** random numbers come from a 128×128 void-and-cluster blue-noise tile, shifted every frame by the golden ratio or the R2 sequence. Its stratified shadow samples keep still frames steady.
* **SVGF denoiser (indirect light):** temporal accumulation (16 frames) with motion vectors and disocclusion checks, then a 4-pass edge-aware à-trous wavelet filter guided by variance. It filters path-traced indirect light (or cascade light if you enable that). With MetalFX off, it also filters direct light (the sampled or MegaLights radiance). The settings were tuned against converged reference images (see below).
* **Settings panel:** a floating **Render Settings** panel (Tab or ⌘,) has a control for every setting, including the GI method and its parameters and the denoiser parameters. It remembers your settings between launches and copies them as `METALRENDERER_*` variables (see [The settings panel](#the-settings-panel)).
* **Debug window:** a floating **Debug** window (I or ⌘I) shows a frame-time graph, GPU time per pass, the scene's instance, triangle and light counts, virtual geometry's cut and streaming, texture streaming, GPU memory and the ray queries' counters (see [The debug window](#the-debug-window)).
* **Contact shade (`contactAOKernel`, on by default):** one short ray a pixel (0.2 m) takes what the GI's probes miss off the indirect light where things meet; rough specular falls back on the same light, so it is occluded too. On the default level the shadow under a sphere reads 0.99 of path traced with it, 1.35 without, and 0.84 at the 0.5 m it started with; the shade under a white sphere, which the lit floor lights, reads 0.83 (0.91 without). 0.05-0.4 ms on the M4 Max.
* **Aerial perspective (`aerialKernel`, on with an atmosphere sky):** a 32x32x32 grid along the camera's rays of what the atmosphere scatters in and lets through, the sky's own light, in front of what the camera sees out to 32 km; 0.02 ms. It adds to the height fog, as in Unreal, and the fog's haze hides most of it where a scene has much.
* **The radiance cascades against the path tracer (`METALRENDERER_BENCH=gilevels`, `Tools/eval/gilevels.py`), fog and air off:** sunlit surfaces, then shade, over the reference: the default level 1.02 and 1.00; the stage 1.03; the courtyard 0.99 and 0.89; the Cornell box 0.97 and 1.08; the stress hall 1.01 and 1.09; the gallery 0.99 and 0.90; the mixed scene 1.01 and 1.09; the market 0.93 and 0.97; the forest 1.00 and 1.09; the valley 1.03 and 0.99; the plant workshop 1.00 and 1.03; the open world's start 0.99 and 1.04 (with the contact shade, as the app has it: the forest 0.98 and 1.01, the valley 1.01 and 0.98). A last line splits the shade by bounce, because a total can be errors that cancel: the courtyard's shade read 1.01 as a first bounce of 1.39 and later ones of 0.43, now 0.89 as 0.90 and 0.88. Three things make that true. A hit sees the sun through a ray (`CascadeSettings.hitRays`): the sun's light map, its texels up to a metre wide and read 1.5 of them off the surface, lit what lies in shade at GI's hits (the forest's first bounce read 2.1 in shade), for 0.1 ms in the courtyard and the city, 0.3 in the mixed scene, 0.65 in the stress hall with its 32 lights and about 1 in a forest. A probe's SH gives the cosine-weighted mean of its bins at its own normal (`CascadeSettings.shNormal`, rcSHKernel): with the plain projection sunlit walls read 0.92 in the Cornell box and 0.90 in the gallery. And a hit whose own light isn't known takes all of the probes' mean, except with one thing on an open stage, the plant and building workshops (`SceneDefinition.cascadeHiddenLight`): there the mean is the stage's and such hits lie inside the thing, and all of it took a tree's later bounces to 2.9. Scenes with plants also ask for the sky through the gaps, about 0.8 ms in a forest. MetalFX's denoiser takes light off what is brighter than its surroundings, the more the higher its exposure, 17% of the direct light off a forest's leaves and grass at its automatic one; with its exposure from the frame's meter (`AutoExposure.denoiserKey`, `RenderSettings.denoiserMetered`; the classic look keeps its own, for its scores' history) the frames with and without it agree (the raw frames: forest 1.04 and 1.09, valley 1.03 and 0.98). Still open: a first bounce in shade of 1.29 in the stress hall and 1.82 in the gallery, which rays don't change, and rooms seen through windows from outside, which read too bright (the building workshop's shade 1.29).
* **Materials that keep their energy (`RenderSettings.energyConservation`, on by default):** specular gets back what one GGX lobe loses between its microfacets, and what it reflects is taken from the diffuse, from a table of the lobe's own albedo in the shader's constants (`Tools/eval/specular_lobe.py`). F90 falls below an F0 of 2%. The `furnace` benchmark and `Tools/eval/furnace.py` read it: in a sky of one colour with a white floor, path traced white metal holds 0.98 of the sky at any roughness, where the frame's fell to 0.26 without it. The frame's traced reflections hold 0.92; spheres in the air, far from the floor, read low in the radiance cascades' diffuse light (0.66 where path traced reads 0.96).
* **Cloth and brushed metal:** a sheen (Charlie's lobe) and anisotropic GGX, from glTF's `KHR_materials_sheen` and `KHR_materials_anisotropy` (their factors, not their textures), `Scene.addPBRMaterial(sheen:...)` or the Material Designer's surface settings. They are shader code and G-buffer use only where a scene has them (`MATERIAL_LOBES`). The **Material lobes** scene shows them (`METALRENDERER_BENCH=lobes`, with a path-traced frame to compare).
* **Solid glass:** closed meshes that bend what is behind them, absorb by their thickness and, with a roughness, scatter it as frosted glass does (`Scene.addSolidGlassMaterial`, glTF's `KHR_materials_transmission`, `_ior` and `_volume`), through the liquids' pass (`Shaders/Liquid.metal`). Frosted glass scatters each pixel's ray once a frame, and MetalFX's denoiser averages it: `frostedKernel` gives the denoiser the glass's own depth and normal there, with flat albedo guides, instead of what the scattered rays happened to find. `METALRENDERER_BENCH=frost` and `Tools/eval/frost.py` score it against the path tracer.
* **Tinted shadows (`RenderSettings.tintedShadows`, on by default):** the light reaching what the camera sees takes the colour of the panes and solid glass on its way (`glassShadowTint`, about 0.03 ms in the Material lobes scene). GI rays and reflections' hits still pass glass untinted.
* **Exposure and tone curves:** exposure in stops and a choice of Filmic (the default, Unreal's image: within 1.3 of 255 sRGB levels of 5.8's output on greys, 5.1 at worst on 108 colour patches), ACES, AgX, Reinhard or none, applied after any upscaler.
* **Everything runs in compute kernels.** The shaders (`Shaders.metal` and the pieces in `Shaders/`) are compiled at runtime, so you can edit them while the app runs and press **R** to reload. A compile error names the file and the line.

## Build and run

You need Xcode 26 or newer, macOS 26 or newer and a Mac with an M3 or later (Metal 4 with ray tracing). Until October 2026 the renderer also ran on M1 and M2, through Metal 3 ("M1 / M2 Macs (history)").

```bash
cd MetalRenderer
Tools/release.sh                                 # the release build, for real frame rates
.build/release/MetalRenderer                     # run it
METALRENDERER_SCENE=demolition .build/release/MetalRenderer   # start in a scene
"$(Tools/build.sh)"                              # or the dev build (seconds per edit), built and run
```

Build with the two scripts rather than `swift run`, `swift build` or Xcode. Only the scripts rebuild the modules that use an `@inlinable` function whose body you changed (`Tools/modules/inlinable.py`). With the others, those modules can keep the old body. The first build compiles every module: about 3 minutes for release, 1.5 for dev (M1 Max). For later builds, see "Build times" below.

You can still open `Package.swift` in Xcode, choose the **MetalRenderer** scheme and **My Mac**, and press Run (the Release configuration for real frame rates). After you edit an `@inlinable` body, build once with a script first, or a module can keep the old body.

> The app finds its shaders through its source path, so run it from this folder rather than copying the binary somewhere else. `METALRENDERER_SHADERS=<path to a Shaders.metal>` points it at another copy of them.

The window opens first; the shaders compile in the background (after an edit that takes two to three seconds, otherwise Metal has them cached and the first frame is there after a quarter of a second). If they fail to compile, the error is printed with the file and line, the window stays empty, and **R** tries again.

**Hot reload.** The dev build (`Tools/build.sh`) watches `Sources` and `Assets` while it runs and applies what you save. Release builds, benchmarks and tests never watch, and `METALRENDERER_HOTRELOAD=0` turns it off.

| You save | What happens |
|---|---|
| A shader (`Sources/MetalRenderer/**.metal`, VFX included) | It compiles again, as **R** does. A failed compile keeps the shaders that work. |
| The game's code (`Sources/Game`: scene builders, gameplay, benchmark modes) | `Tools/hotreload.sh` builds the Game module alone and links it into a bundle against the running binary. The app loads it and builds the scene again with the camera where it was. |
| The scene's file (`Assets/Scenes/<kind>.scene`), or the saved plants or buildings (`Assets/Plants`, `Assets/Buildings`) | They are read again and the scene is built again. The app's own saves don't count. |
| Code in any other module (the engine, a system, the editors) | Nothing reloads. The app says to rebuild and relaunch. |

How a game reload behaves:
- **Timing (M1 Max):** about 5 s to build the game's code, then the scene's own build. In total about 5.5 s from the save to the new frame in the light scenes, and 21 s in the demolition scene, which takes 13 s to build either way. A rebuild and relaunch take 6 s and 20–27 s.
- **What it keeps:** the camera, the panels and the editors.
- **What it resets:** the scene's gameplay (its `SceneBehaviour`) and the game's own statics.
- **A build error:** printed, and the code that was running keeps running.
- **Rows:** if the game's settings rows changed, the settings panel is made again where it was.
- **Old code:** stays loaded until you quit, so each reload adds about 3 MB. The Objective-C runtime notes that the game's classes are "implemented in both"; that is expected.

Materials, effects, props and HDRIs aren't watched: their editors already update the scene as you edit.

`swift test` runs the unit tests (`Tests/`): every setting's `METALRENDERER_*` name round-trips through Copy as Env and back, and no setting is missing from the settings table.

**Build times.** The code is library modules: the core, the engine, the editors and the game (README, "Source layout"). The app (`Sources/MetalRendererApp`) is only their entry point, so the app and the tests share one build of each. Release compiles each module whole; on an M1 Max that is about a minute after an engine edit, most of it the optimiser over the engine on one core, and 10–35 s after a system's, an editor's, the game's or the core's. Build release with `Tools/release.sh` (`swift build -c release`, after the modules above an `@inlinable` body that changed are marked for rebuilding). Release builds are testable, so `Tools/release.sh` and `Tools/release.sh test` share `.build/release` and switching between them costs nothing. To iterate, use the dev build: the debug configuration with `-O`, incremental, in `.build-dev`. A one-file edit rebuilds in 3–6 s, and it draws the same images at the same speed. Quote release numbers.

```bash
Tools/build.sh                                  # builds it and prints the binary's path
Tools/build.sh test --filter 'CityTests'        # tests in it
```

A debug build warns about any function that takes the type checker over 600 ms, or an expression over 300 ms. Give it explicit types or split it. The warnings show only for the files a build compiles, and `render.sh` keeps only errors, so look for them after a clean dev build (`Tools/build.sh 2>&1 | grep "to type-check"`).

Where the time goes (M1 Max, October 2026; one module, then the modules):

| Build | Clean | An engine edit | A system's edit | An editor's edit | The core's edit | The game's edit | An interface change |
|---|---|---|---|---|---|---|---|
| Dev (`Tools/build.sh`) | 75 → 84 s | 13 → 5.5 s | 13 → 2.8–5 s | 13 → 4.4 s | 13 → 3 s | 3.6 → 4 s | 14 → 9.9 s (the core's), 23 s (the engine's) |
| Release | 290 → 192 s | 225 → 64 s | 225 → 11–30 s | 225 → 34 s | 225 → 22 s | 28 s | 252 → 172 s (the core's), 97 s (the engine's) |

A system's edit, by module (dev, release): the plants 4.5 s and 10.6 s, the physics 2.9 s and 28 s, the characters
3.5 s and 30 s, the effects 3.8 s and 16 s, the materials 3.1 s and 26 s, the buildings 5 s and 22 s, the landscape
2.8 s and 18 s.

* **An edit** recompiles its module. The modules above it are compiled again only when the module's interface
  changed (an added declaration, a changed signature), or one of its `@inlinable` bodies did.
* **A clean release build** compiles the systems side by side once the core is done, and the editors and the game once
  the engine is, so it is faster than one module; a clean dev build pays a little for the modules' interfaces
  (`package` declarations written for the modules above).
* **An engine edit that changes its interface** costs more in the dev build than before (23 s against 14): the editors
  and the game check what they use of the new interface. In release it costs less (97 s against 252): every module
  is smaller than the one module was.
* **A dev edit** recompiles only its own file (about 1.5 s). The rest is the job that writes its module's interface for
  the modules above and the tests: it type-checks every declaration of the module and optimises the accessors that
  `-enable-testing` exposes, which is why a small module's edit is cheap.
* **A release edit** is mostly SIL optimisation and type checking on one core, spread over its whole module. Code
  generation already runs on every core.
* **A new worktree** starts the dev build in the background when the session starts (`Tools/warmup.sh`, the SessionStart hook), so the first `render.sh` or `related.sh` finds it built or waits for it.
* `Tools/perf/buildtime.sh` measures all of this on a copy of the tree (clean, no-op and one-line edits; `--rev <commit>` for a commit, `--stats` for the compiler's phases). Run it before and after a change to the build.
* Tried, and no faster: no index store in the dev build, `-gline-tables-only`, cross-module optimisation off in the dev build (it is off now, for the modules' sake: it cost nothing), a C entry point (the link still waits for the module), module emission per file, and leaf modules taken off the one module as it was (only 3.5% of its code depended on nothing else; the modules came after the folders' cycles were cut). An app build without `-enable-testing` would make an edit about 4.5 s faster, but SwiftPM's debug builds always enable testability (`--disable-testable-imports` is an option of `swift test` only).

### Benchmark mode

```bash
METALRENDERER_BENCH=1 swift run -c release
```

This runs a fixed animation through a list of settings (GI bounces, denoiser, render scale, upscaling), times each GPU pass, prints a table, and quits. Set `METALRENDERER_BENCH_DIR=<folder>` to also save one PNG per setting. Benchmarks run without a window: no Dock icon, and the focus stays with whatever app is in front. They render into offscreen textures the size of the window on a Retina screen (1280×800 points at 2×), so the PNGs and timings match a windowed run; `METALRENDERER_WINDOW=1` shows the frames in the window instead. `METALRENDERER_BENCH=shot` renders one still of the default look (paused at t = 5 s; `METALRENDERER_SHOT_FRAMES` sets the frames after warm-up), to check what a change does with any of the `METALRENDERER_*` overrides below. Use `METALRENDERER_BENCH=quality` to render the same frames natively and with MetalFX instead, so you can compare the PNGs. Use `METALRENDERER_BENCH=noise` to render white- and blue-noise sampling next to converged reference images, made by averaging thousands of frames of the paused scene. Use `METALRENDERER_BENCH=denoise` to render a few frames for scoring denoiser changes against those references. Set `METALRENDERER_DENOISE`, for example `passes=3,tpasses=2,sigma=2,history=16,antilag=1,separate=1`, to override the denoiser in every setting without rebuilding (`tpasses` is the pass count with cascade GI).

Each pass runs in its own command buffer so it can be timed, which serializes the whole frame. A pass that runs in more than one buffer per frame (reflections, composite with its reference averaging) reports the sum; before October 2026 it reported only its last buffer. Set `METALRENDERER_BENCH_SPLIT=0` to encode frames exactly as the app does (one command buffer, with radiance cascades overlapping the denoiser) and report only whole-frame GPU time. `METALRENDERER_OVERLAP=0` turns that overlap off, for A/B timing. The table's last column, `cpu`, is the CPU's own work per frame (animation, uploads, encoding), without its waits for a frame slot and the drawable; the Debug window shows the same number as "encode".

Use `METALRENDERER_BENCH=shadow` to score the default direct light (MegaLights, in Cornell) against a converged reference, in static, moving and camera-move frames. `METALRENDERER_PAN=rotate` makes the camera-move ("pan") frames a pure rotation. `METALRENDERER_GI` takes `blue` and `factor` (0 = no upscaling; see `Benchmark.swift`).

Use `METALRENDERER_BENCH=stress` to time the stress scene against light count (1 to 256), object count (0 to 2000) and GI method, and `METALRENDERER_BENCH=stressq` to score its direct light at 32 and 128 lights, and its final image, against converged references. `METALRENDERER_SCENE=stress,objects=400,lights=32` loads the stress scene in every setting of any mode. `METALRENDERER_TLAS=<frames>` sets the rebuild interval of the top-level acceleration structure (1 = every frame). `METALRENDERER_BENCH_ONLY="32 lights|camera"` runs only the settings whose names contain one of these strings.

`METALRENDERER_MATH=relaxed` compiles the shaders with relaxed instead of fast math (infinities and NaNs behave exactly), to rule fast math out when an image looks off; `safe` also keeps the order of every operation. `METALRENDERER_VARIANTS=0` runs every kernel's general pipeline instead of its variant with the configuration's flags compiled in (see "Kernel variants" in the notes below), and `=log` prints each variant as it is made. `METALRENDERER_RT_STATS=1` compiles the ray queries' counters in (the Debug window can also turn them on), and benchmarks print them per setting: rays, and per ray the triangle and box candidates Metal's traversal handed the queries, in all and for each class of ray (camera, shadow, GI, specular, far, light map: what it is for, which a ray carries in bits 8–11 of its mask, `rayMask`, and the queries take off before Metal sees it). The path tracer's rays are the camera's. Metal can't count its nodes, so in those builds every triangle is non-opaque, to be counted as a candidate, and tracing is slower.

Use `METALRENDERER_BENCH=gallery` for the glTF gallery. It renders path-traced references (full BRDF, full-detail meshes, 4 bounces; skip them with `METALRENDERER_GI_REFS=0`), then the overview and a close-up with full-detail meshes and with virtual geometry at 0.5, 1 and 2 px, alternating so heat affects them alike, and the camera fly-through. Score it with `Tools/eval/gallery.py`.

These variables apply to the gallery and to models in general:
* `METALRENDERER_SCENE=gallery` starts the app in the gallery; `model=<path>` adds a model, as File > Open does.
* `METALRENDERER_GALLERY="owl|demon"` loads only the matching files; `METALRENDERER_ASSETS=<folder>` uses another folder.
* Virtual geometry:
  * `METALRENDERER_VG=0` turns it off; `METALRENDERER_VG_TAU=<px>` sets the allowed error.
  * `METALRENDERER_VG_SYNC=0|1` forces background or synchronous cut updates; benchmarks run them synchronously.
  * `METALRENDERER_VG_TEST=<model.glb>` builds a model's DAG, checks its invariants, round-trips the cache file and exits.
  * `METALRENDERER_BENCH=vgdebug` renders every geometry debug view at the gallery overview and close-up, with virtual geometry and (for triangles, triangle size and cost) full-detail meshes; set `METALRENDERER_BENCH_DIR` for the PNGs.
  * `METALRENDERER_VG_WAIT=0` turns the wait rule off: every changed cut is built at once.
  * `METALRENDERER_BENCH=vglab` and `METALRENDERER_BENCH=vglabfly` run the VG lab (see "VG lab"); run `vglabfly` with `METALRENDERER_VG_SYNC=0`, so the cuts and builds happen in the background, as in the app.
  * `METALRENDERER_SCENE=vglab,objects=<n>` starts the VG lab with `n` instances in its field.
* Textures:
  * `METALRENDERER_TEXTURE_STREAMING=0` loads every texture whole, capped at `METALRENDERER_TEXTURE_SIZE` (default 2048).
  * `METALRENDERER_TEXTURE_BUDGET=<MB>` sets the streaming heap.
  * `METALRENDERER_TEXTURE_DEBUG=1` prints each texture's wanted and resident level.
* `METALRENDERER_SPECULAR=0` turns specular off.

For the lights:
* `METALRENDERER_SCENE=spots|sun|area|tubes|emissive|mixed|fog` starts in a light demo scene (`fog` = the Misty hall). `market` starts in the Night market; add `lights=16384` for the bulb count (`METALRENDERER_SCENE=stress,lights=4096` works the same way).
* `emissivelights=0`, added to `METALRENDERER_SCENE` or set as `METALRENDERER_EMISSIVE_LIGHTS=0`, turns emissive-mesh lights off.
* `METALRENDERER_SCENE=check=empty,model=Tools/test-assets/punctual-lights.gltf` shows the glTF light test file (a point, a spot and a sun) on an empty floor.
* `METALRENDERER_BENCH=lights` renders each demo scene paused at t = 5 s: direct light only, then each GI method, then moving. `METALRENDERER_LIGHTS_SCENES="sun|mixed"` picks scenes.
* `METALRENDERER_BENCH=speccheck` checks that direct specular light is counted once. It renders the studio, the stage and the garage with direct light only through each direct-light path (Sampled and MegaLights) and against an accumulated reference; `Tools/eval/specular.py` prints each image's brightness over the reference's, which should be 1.00, its PSNR and its flicker.
* `METALRENDERER_BENCH=lightcheck` cross-checks the closed-form area lights. A rect, a tube and a sphere light are each rendered over a floor next to an emissive-mesh twin of the same shape and radiance, converged over 1024 frames. The mesh estimator is unbiased, so the pairs should match:
  * the sphere matches its twin within 0.1%;
  * the rect within 1%;
  * the tube within 7%, which is the extra light from the capsule twin's end caps.

For many lights:
* `METALRENDERER_DIRECT=sampled|megalights` picks the direct-light method (MegaLights by default).
* `METALRENDERER_MEGALIGHTS="samples=3,tree=1,capacity=128,cutoff=0.002,partition=1,guide=1,guideweight=0.25"` overrides MegaLights' settings (these are the defaults; see "MegaLights" under "Many lights").
* `METALRENDERER_SAMPLED_LIGHTS="candidates=8,rays=1,grid=1,gcells=16,glevels=2,gsize=1,gscale=3,gslots=32,gk=8,gshare=6"` overrides the sampled lights' settings (these are the defaults; `g*` is the light grid: cells per axis, levels, the first level's cell size in metres, the size factor per level, reservoirs per cell, table candidates per reservoir, and how many of `candidates` come from the grid).
* `METALRENDERER_LIGHT_TABLE=1` or `0` forces the light-table shader variant on or off (normally on above 256 lights).
* `METALRENDERER_BENCH=manylights` times the stress scene at 1 to 16384 lights with Sampled and MegaLights, then the Night market at 1024, 4096 and 16384 bulbs.
* `METALRENDERER_BENCH=manylightsq` renders direct light only (640×400) at 32, 128, 1024 and 4096 lights with Sampled and MegaLights (both with and without MetalFX), still and moving, against accumulated references (every light traced up to 1024 lights; above that, sampled lights, which are unbiased). `METALRENDERER_BENCH=marketq` does the same in the Night market at 4096 bulbs, with Sampled's candidates from the table alone and from the light grid. `METALRENDERER_BENCH=sampledcheck` accumulates sampled lights, from the table and from the grid, and MegaLights, against every light traced in each light-type scene. `Tools/eval/manylights.py` scores all three.

For the fog:
* `METALRENDERER_FOG=0` or `1` turns it off or on in every scene's preset.
* `METALRENDERER_FOG_SET="density=0.03,g=0.6"` overrides its settings. The keys are `on`, `density`, `falloff`, `base`, `g`, `ambient`, `noise`, `tile`, `far`, `haze`, `volumes` and `reflections`.
* `METALRENDERER_BENCH=fog` renders each fog scene paused at t = 5 s with cascade GI. It renders fog off, the preset, no local volumes, no fogged reflections, path-traced GI and the scattering view, then moving frames (natively and 3× upscaled).
* `METALRENDERER_BENCH=fogcheck` renders the froxel grid against a reference that marches every camera ray in 32 steps, each with its own shadow ray, averaged over 512 frames. It renders direct light only, as the scattering view and as the final image, for the Misty hall, the spots and the sun scene.
* Both fog modes take `METALRENDERER_LIGHTS_SCENES`.

For the crowd:
* `METALRENDERER_SCENE=crowd` starts in the Crowd scene; add `characters=32768`, `poses=128` and `detail=0`...`4` for its size, the number of poses the GPU animates and their level of detail (`METALRENDERER_SCENE="crowd,characters=8192,poses=64"`).
* `METALRENDERER_BENCH=crowd` times it against the number of poses, of characters and the level of detail, then renders a still and a camera move. With `METALRENDERER_CROWD_CHECK=1` every captured frame compares the vertices the GPU skinned with the CPU's.
* `METALRENDERER_CROWD=frozen` skips the per-frame skinning and refits: the crowd keeps the pose the CPU gave it at load.

For the city:
* `METALRENDERER_SCENE=city` or `citynight` starts in the City; add `seed=7` (the plants' seed too), `blocks=1`...`10`, `style=mixed|oldtown|residential|warehouse|office|modern`, `lit=0.5`, `rooms=0.3` and `textures=0` (`METALRENDERER_SCENE="citynight,blocks=1,style=oldtown"` is one block of old houses at night).
* `METALRENDERER_BENCH=city` renders it from above, from the road and in front of one building, a block of each style, flat against textured, and the night with the frame before; then times it at 1 to 100 blocks by day and at night.

For the sky:
* `METALRENDERER_SCENE=valley` starts in the Open valley.
* `METALRENDERER_SKY=constant`, `atmosphere` or an image path overrides every scene's sky.
* `METALRENDERER_SKY_SET="coverage=0.5,wind=20"` overrides the clouds. The keys are `clouds`, `coverage`, `density`, `base`, `thickness`, `scale`, `erosion`, `wind`, `winddir`, `shadows`, `strength`, `exposure` and `over` (clouds over an image).
* `Tools/test-assets/make-test-sky.py out.hdr [elevation] [azimuth]` writes a synthetic equirectangular test sky with a sun.
* `METALRENDERER_BENCH=sky` renders the valley at morning, forenoon, noon, afternoon and evening, from the ground and from the air, plus the sun and mixed scenes. It adds clear-sky, no-cloud-shadow and constant-sky variants, then moving frames. It takes `METALRENDERER_LIGHTS_SCENES`.
* `METALRENDERER_BENCH=skycheck` renders the valley in the afternoon, with a cloud shadow's edge in view. Each GI method runs against a 4-bounce path-traced reference, for the final image and indirect light, with cloud shadows on and off.

For the plants:
* `METALRENDERER_SCENE=forest` starts in the Forest; `trees=2500`, `undergrowth=100` (bushes, ferns and grass, percent) and `seed=1` change it. `seed` also picks the valley's trees.
* `METALRENDERER_SCENE=forest,cards=1` shows the trees' leaves as cards; `baked=1` bakes the plants into plain meshes, which stand still; `voxels=1` traces far plants as their voxels.
* `METALRENDERER_FOLIAGE="wind=0.4,dir=25,gusts=0.7,season=0.3,translucency=1,lod=2"` sets the Foliage section of the panel.
* `METALRENDERER_BENCH=forest` renders the forest paused (from the clearing, from above, close to a trunk, with 10,000 trees), then moving, natively and at 3×.
* `METALRENDERER_BENCH=forestcheck` renders the checks described under "Generated plants".
* `METALRENDERER_FOLIAGE_TEST=<seed>` builds every plant, times and checks them, and exits; with `METALRENDERER_FOLIAGE_TEXTURES=<folder>` it also writes the generated textures there as PNGs.
* `METALRENDERER_SCENE=world` starts in the Open world; `seed`, `trees` and `undergrowth` change it as they change the Forest, and `lit` the share of lit windows at night. Its day starts in mid-morning: `METALRENDERER_VIEW=tod=0.6` starts it at midnight (`tod=0.41` as the sun sets). `METALRENDERER_BENCH=worldnight` renders the night from a street, a street corner, above the first city and 2 km from it, then drives 600 m down a street; `METALRENDERER_BENCH=worlddusk` renders the first city from above and from a street at eleven times from afternoon to the next morning, then lets 20 s of dusk go by in each view; `METALRENDERER_BENCH=worldground` renders the first city's ground: a junction of two streets from above and from its corner, a courtyard, the last street and the fields beyond it, the roads from over the city and from 2 km, and the junction at night; `METALRENDERER_BENCH=worldroads` renders the road from the first city to the next one: from the junction it leaves by, from the fields, before its deepest cutting and its highest bank, in the woods, from above, all of it from over the city, from short of the other city and at night, then flies 600 m along it; with `METALRENDERER_SHOT_SWAP=<k>` a setting ends, and its picture is taken, `k` frames after its scene is first made again (around another tile, or with the cities' lights). `METALRENDERER_BENCH=world` renders it from where it starts, from a street, in the woods and from above, then flies 600 m across its tiles, and renders the start with the scene's origin elsewhere and a place 50 km out. `METALRENDERER_WORLD_TEST=<seed>` makes the tiles around the first city, says what they hold and how long they took, and exits. `METALRENDERER_WORLD_GROUPS=0` makes every tile's trees again with every scene, as the scene's own instances (for comparing with the groups they are in otherwise).
* `METALRENDERER_SCENE=physics` starts in the physics scene (`,bodies=…,particles=…,cloth=…,substeps=…,physics=gpu|cpu`). `METALRENDERER_BENCH=physics` renders it paused at 5 s under each API (the GPU's steps put everything in the same place under both) and with the CPU's steps, then times the first 5 s moving at 96, 512 and 2048 bodies on the GPU and 32 and 96 on the CPU. `METALRENDERER_BENCH=physicsdemo` records its demo, 30 s from the first drop along a camera track (`video.sh -m physicsdemo`).
* `METALRENDERER_SCENE=ragdolls` starts in the ragdoll scene (`,ragdolls=…,substeps=…,physics=gpu|cpu`). `METALRENDERER_BENCH=ragdolls` renders it paused at 5 s under each API and with the CPU's steps, then times the first 5 s moving at 8, 24 and 96 ragdolls on the GPU and 8 and 24 on the CPU. `METALRENDERER_BENCH=ragdollsdemo` records its demo, 20 s from the drop along a camera track (`video.sh -m ragdollsdemo`).
* `METALRENDERER_SCENE=hair` starts in the hair scene (`,hair=…` drawn strands a guide, `,fur=…` furry bodies, `,substeps=…,physics=gpu|cpu`). `METALRENDERER_BENCH=hair` renders it paused at 5 s under each API and with the CPU's steps, then times the first 5 s moving at 4, 12 and 24 strands a guide on the GPU and at 4 on the CPU. `METALRENDERER_BENCH=hairdemo` records its demo (`video.sh -m hairdemo`), and `hairviews` its views of the strands' light, albedo and normals and close-ups.
* `METALRENDERER_SCENE=softbodies` starts in the soft body scene (`,soft=…` soft bodies, `,cells=…` lattice cubes along each one's longest side, `,substeps=…,physics=gpu|cpu`). `METALRENDERER_BENCH=soft` renders it paused at 1.5, 3 and 5 s, under each API, with the CPU's steps and in its normals and direct light, then times the first 5 s moving at 16, 48 and 128 soft bodies on the GPU, at 16 with 10 cells, and at 16 and 48 on the CPU. `METALRENDERER_BENCH=softdemo` records its demo, 20 s from the throw along a camera track (`video.sh -m softdemo`).
* `METALRENDERER_SCENE=muscles` starts in the muscles scene (`,character=0|1`, `,fleshragdolls=…` ragdolls with flesh, `,flesh=…` the lattice's spacing in cm, `,skin=embedded|sliding`, `,body=skin|muscles` the character drawn as its skin or as an écorché, `,muscle=…` the muscles' strength, `,substeps=…,physics=gpu|cpu`). `METALRENDERER_BENCH=muscles` renders it paused at 2 and 5 s, under each API, with the CPU's steps, in its normals and direct light, close to the character in each skin, the écorché from its front, back and side, close to its chest, hips, shoulder, skull, knee, hand and spine, in its normals and as it dances, and to the ragdolls, then times the first 5 s moving at lattices of 5, 4, 3.5 and 3 cm, with 0 and 6 ragdolls, with the sliding skin, as the écorché and on the CPU. `METALRENDERER_BENCH=musclesdemo` records its demo, the character's whole 48 s routine along a camera track, and again as the écorché (`video.sh -m musclesdemo`).
* `METALRENDERER_SCENE=fluids` starts in the fluids scene (`,liquid=all|water|blood|honey`, `,solver=auto|pbf|mpm`, `,water=…,blood=…,honey=…` each liquid's solver, `,fluid=…` the most particles a liquid pours, `,physics=gpu|cpu`). `METALRENDERER_BENCH=fluids` renders it paused at 2, 4 and 6 s, at 6 s under each API, each liquid alone, all by PBF and all by MPM, in its normals and albedo, and path traced, then times the first 5 s moving on the GPU, 5 s from 12 s at 16k, 32k and 64k particles a liquid, and the first 5 s on the CPU at 2k. `METALRENDERER_BENCH=fluidsdemo` records its demo, its first 20 s along a camera track (`video.sh -m fluidsdemo`).
* `METALRENDERER_SCENE=shapes` starts in the SDF shapes scene. `METALRENDERER_BENCH=shapes` renders it paused with radiance cascades, then with path tracing and ReSTIR on its glowing shapes, and in the normals, triangles (here: the shapes' materials) and traversal cost views; then it times moving frames and a camera move (settings named by what they show: `cascades`, `pt`, `normals`). `METALRENDERER_BENCH=shapesdemo` records its demo: 30 s along a camera track with the showcase's lens, as a 30 fps JPEG sequence; `.claude/skills/offscreen/scripts/video.sh -m shapesdemo -o demo.mp4` makes the mp4 (with ffmpeg; it does `showcasevideo` too).
* `METALRENDERER_FLIGHT="x,y,z,frames"` flies the camera in every benchmark setting: metres a second, and with `frames` there and back again, turning every so many frames.
* `METALRENDERER_CACHE=0` makes everything a generated scene derives again (its textures, the plants' voxels, the world's tiles) instead of taking it from `~/Library/Caches/MetalRenderer/generated`. `METALRENDERER_CACHE_MB=4096` caps that folder.

The models in `Assets/` (596 MB) are stored with [Git LFS](https://git-lfs.com): install it before cloning (`brew install git-lfs && git lfs install`), or run `git lfs pull` afterwards. `.gitattributes` sends 3D models (`.glb`, `.fbx`, `.obj`, `.usd(z)`, `.blend`), HDR skies (`.hdr`, `.exr`) and the buffers and textures under `Assets/` to LFS. Put any glTF files there. The caches in `Assets/.metalrenderer-cache/` (4.4 GB for the 11 sample models: 1.9 GB of geometry DAGs, 2.5 GB of texture mip chains) can be deleted at any time; they're rebuilt on the next load.

Use `METALRENDERER_BENCH=gi` to compare the GI methods. It first renders 8-bounce, unclamped path-traced references by averaging thousands of frames of the paused scene; skip them with `METALRENDERER_GI_REFS=0` once you have them. Then, for each method, it renders a static frame, the next one (for flicker), an indirect-only frame, a moving frame, a frame at the end of a scripted camera move, and a frame with MetalFX on. `METALRENDERER_GI_MODES` picks the methods, for example `pt,pt-lightmaps,cascades,cascades-hq`. `METALRENDERER_GI` overrides GI settings everywhere, for example `mode=pt,bounces=4` or `mode=cascades,spacing=4,b1=0.25`. `METALRENDERER_TG`, for example `trace=16x8`, overrides a kernel's threadgroup size.


`Tools/eval/` scores the saved PNGs against reference images committed in `Tools/eval/refs/` (PSNR and flicker; see its README).

Use `METALRENDERER_BENCH=pathref` for the app's reference pictures (see "Reference rendering"): "Path traced" and "Accumulated passes" side by side, paused, in the Cornell room, the gallery, the area-light studio, the mixed-lights room, the emissive room, the stress hall (with window glass), the misty hall (fog) and the night market (4,349 lights), at 0.5× for 512 frames each (`METALRENDERER_PATHREF_FRAMES`); then the path tracer with the clock running and with the camera moving, where every frame starts over.

Use `METALRENDERER_BENCH=hwrt` to time ray tracing (in hardware from M3 on, in software before): moving frames through MetalFX's denoising scaler, path traced and with radiance cascades, in the Cornell room and the stress hall (`cornell pt`, `stress cascades`, …). `METALRENDERER_BENCH=hwrtq` renders the denoiser's frames (the Cornell room, the stress hall and the gallery, whose models reflect) for `Tools/eval/hwrt.py` to score against supersampled 1920×1200 references, and `METALRENDERER_BENCH=api` runs the same frames through Metal 3 and Metal 4 (settings `<scene>, metal3|metal4`; `METALRENDERER_API=metal3|metal4` picks the API for every setting). Settings that need something the GPU or the system lacks are skipped, and the run says which (`skipped: … (needs the MetalFX denoiser)`); `METALRENDERER_CAPS=rt,denoiser` keeps only the capabilities it names (`rt`, `hwrt`, `denoiser`, `metal4`, or `none`), to try that on a GPU that has them all. Without `rt` the renderer refuses to start, as it does on a GPU without Metal ray tracing. The results are under "Hardware ray tracing, MetalFX's denoiser and Metal 4".

Benchmarks render into offscreen textures, so the window server never paces them. With `METALRENDERER_WINDOW=1` it can: on an M4 Max under macOS 26.5 it handed drawables out at the display's rate (8.0–8.3 ms a frame) even though display sync is off. The pass that writes the drawable then waits for it, and its time, or the whole frame's with `METALRENDERER_BENCH_SPLIT=0`, reads as the display's period (8.0 ms for a frame that takes 0.8 ms); the GPU also idles between frames and clocks down, which inflates every other pass. If `span` sits near your display's period whatever the setting, this is happening. The M4 Max numbers in this file were taken into a texture.

The benchmark renders frames back to back without vsync, so the GPU's clock stays steady. Long runs can still throttle as the GPU heats up, so compare timings from short runs. The lists of settings are in `Benchmark+Modes.swift`, one function per mode.

## Controls

| Key | Action |
|---|---|
| Drag mouse | Look around (from a body in the physics scene: grab and drag it, release to throw it) |
| Scroll | While holding a body: farther (up) or nearer (down) |
| W A S D, Q E | Move, down/up (hold Shift to move 3.2× faster; the speed is in the panel) |
| Space | Pause animation |
| G | Toggle global illumination |
| M | GI method: path traced, radiance cascades |
| N | Toggle denoiser (shows the raw 1-spp signal) |
| [ ] | Fewer / more GI bounces (path traced) |
| - = | Lower / raise render resolution |
| U | Upscaling (MetalFX denoiser): off, 1.5×, 2×, 3× (output is capped at the window's pixel size) |
| B | Toggle blue-noise sampling (on by default; the tile is generated once, in the background of the first launch, and kept in `~/Library/Caches/MetalRenderer`) |
| ` (backtick), ⇧⌘S | Solid shading: every surface flat grey under a studio light, nothing else drawn (see "Solid shading") |
| 1–8 | View: final, raw direct, raw indirect, normals, albedo, history length, indirect only, GI debug (cascades: probe grid over interpolation confidence) |
| 9, 0 | Cycle the geometry debug views (see below); back to the final image |
| L | Freeze LOD: virtual geometry keeps choosing detail for where the camera is now |
| T | Reference picture: off, accumulated passes, path traced (see "Reference rendering"; pause with Space to let it converge) |
| R | Hot-reload the shaders. It compiles in the background: the view keeps drawing with the old shaders until the new ones are ready, and keeps them if the compile fails |
| ⌘O, drop files | Add glTF models (`.glb` / `.gltf`) in front of the camera, or an HDR sky (`.hdr` / `.exr`) |
| Tab, ⌘, | Show or hide the Render Settings panel |
| I, ⌘I | Show or hide the Debug window |
| P | Show or hide the loading overlay (see "The loading overlay" below) |
| Z, ⇧⌘D | Show or hide the day bar (see "The day bar" below) |
| K, ⌘E | Show or hide the Plant Editor (see "The plant editor" below) |
| J, ⌘B | Show or hide the Building Editor and its Floor Plan window (see "The building editor" below) |
| X, ⇧⌘E | Show the VFX Editor (see "The VFX editor" below) |
| O, ⇧⌘M | Show the Material Designer (see "The Material Designer" below) |
| F | Workshops and the VFX stage: frame the plants, the building or the effects (drag orbits about them, scroll zooms, W A S D pan) |
| C (hold) | Plant workshop: the saved plant in place of the edited one |
| V | Walk (the building workshop, the city, the open world) or fly again |
| Walking: W A S D, Shift, Space, C or Control | Walk, run, jump, crouch (Space no longer pauses while walking) |
| Walking: E or a click | Open or shut the door, flip the light switch, call the lift you look at |
| Walking: F, 0–9 | The flashlight; in a lift, its floor (0 the ground floor) |
| ⌘Z, ⇧⌘Z | Undo, redo the plant editor's or the building editor's edits |

### The day bar

In the scenes with a day (the open world, the city, the valley, the forest, the sun courtyard) a bar at the bottom of the view shows the time of day as a clock. Dawn, Noon, Sunset and Night switch to that time and hold the day there, while the rest of the scene goes on moving; the slider picks any hour; the play button lets the day run again from where it is (and un-pauses), pause holds it. The open world's clock goes round the 24 hours with its night. The valley, the forest, the city and the sun courtyard only have a sun that goes from morning to evening (and back), shown as 07:00 to 19:00. In the city, Night switches to the City at night scene, and the day's times switch back. Render Settings has the same times in "Camera and time", with `Hold time of day` (`METALRENDERER_VIEW=dayhold=1,tod=…`: with the day held, `tod` is the time of the day itself, as a share of the scene's cycle, not an offset from the running clock). A jump of more than half an hour of the day starts the GI's history over, so the old light doesn't smear into the new. `DayClock.swift` has the clocks; `DayBar.swift` the bar.

The window title and the Debug window show the resolution, frame rate and GPU time. The panels never take keyboard focus, so the keys above keep working while it's open, and changes you make with the keys show up in it.

### The settings panel

* **Sections** fold with their triangles; the panel scrolls and can be resized, and keeps the size you drag it to. Rows that don't apply to the current mode are hidden (the stress scene's object count, each GI method's parameters, ReSTIR's, fog's while it's off).
* **Show advanced** (at the bottom) adds every remaining setting: the light grid's shape; fog's base height, noise tile, wind and albedo; the clouds' thickness, size, erosion, wind direction and shadow strength; an HDR sky's exposure; and a Memory section (texture budget).
* **Camera and time:** exposure (EV) and the tone curve, the field of view, the move speed, the animation's speed, and, in the scenes with a day cycle, the time of day (an offset into the cycle that moves only the sun and the sky; it works while paused). In the Open world that is the whole day: 41% is sunset, 60% midnight. At their defaults (0 EV, ACES, 60°, 1×) images are bit-identical to before.
* **What the GPU can't run** stays listed and greyed out: the MetalFX denoiser (Rendering > Upscale) and its frame interpolator. The launch log's first line says what was found (`Metal ray tracing: hardware, MetalFX denoiser: yes, Metal 4: yes (ray tracing: yes)`). Metal ray tracing and Metal 4's are not optional: a GPU without them is refused at launch ("This GPU doesn't support Metal 4 ray tracing (an M3 or later), which the renderer needs"). Metal 4 with ray tracing needs an Apple9 GPU (M3, M4 and later); M1 and M2 have Metal 4 but not its ray tracing. A saved setting or an environment variable that asks for something missing falls back to the default with a line in the log.
* **Denoiser:** a caption says what the generic rows (passes, σ, history, anti-lag) filter in the current mode.
* **Remembered:** settings are saved (UserDefaults) half a second after each change and restored at the next launch, except the pause, the view, the reference picture, Freeze LOD and added models. `METALRENDERER_SETTINGS=default` starts from the defaults instead. Benchmarks never read or write them.
* **Copy as Env** puts the `METALRENDERER_*` variables that reproduce the current settings on the clipboard, listing only what differs from the defaults (fog and sky from the scene's preset). They work in a normal launch, where they override the saved settings, and in benchmarks, where they apply to every setting. A key the app doesn't know, or a value it can't read, is reported on the console and skipped. `METALRENDERER_DUMP_SETTINGS=1` prints the settings as JSON at startup, to compare two launches. The camera pose and where added models were placed aren't included.

The environment variables, in a normal launch and in benchmarks: `METALRENDERER_SCENE`, `METALRENDERER_GI` (now also `on=0` for GI off), `METALRENDERER_DENOISE`, `METALRENDERER_SAMPLED_LIGHTS`, `METALRENDERER_FOG_SET` (now also `albedo=r:g:b` and `wind=x:y:z`), `METALRENDERER_SKY_SET`, and `METALRENDERER_VIEW="exposure=1,tonemap=agx,fov=70,speed=5,timescale=0.5,tod=0.25"` (plus `view=<index>` and `paused=1` outside benchmarks; `reference=off|accumulated|pt,refbounces=8,refspp=1,refmax=0` for the reference picture). The plain ones (`METALRENDERER_DIRECT`, `_API`, `_VG`, `_VG_TAU`, `_SPECULAR`, `_TEXTURE_BUDGET`, `_FOG`, `_SKY`) set defaults, as before.

### The loading overlay

A box in the bottom-left corner of the view shows what loads in the background, and how far it is. It comes up when
something has been loading for 0.3 s, and fades out 2 s after everything is done. It is drawn by AppKit over the view,
so frames, screenshots and benchmarks never have it. P (or Loading Progress in the app menu) turns it off, and on again;
the choice is kept.

* **A scene switch** (and a tile of the open world as the camera reaches it): its steps in order, each with a count,
  the item it is on, a bar and how long it took. **Shaders** (the pipelines, specialised for the scene's light types:
  1.5–3 s on an M1 Max, so the last six sets are kept, and a scene with light types seen before takes its set at once;
  R drops them), **Scene**
  (the gallery's and the showcase's models one by one, an added model, a first load's virtual geometry), **Textures**
  (each model's cache file, or the images decoded when textures don't stream), **Buffers**, **Metal BLAS** (by batch,
  with the MB built), **Virtual geometry**, and **Install** (on the render thread, after the frames in flight). The old
  scene keeps drawing until then. Picking another scene meanwhile drops the load: the gallery stops loading models and
  the BLAS stop between batches. A line on the console sums it up: `Loaded Gallery (Assets) in 2.4 s: shaders 1.5 s, …`.
  Loads run one at a time, each numbered (`SceneLoadQueue`): only the latest asked for is put in, and going back to
  the scene drawn while another loads drops that load.
  **What a scene keeps of the one before** is its `SceneChange` (`Renderer.install`; the `scene-switching` skill has
  the table): another kind is *switched* to (its camera, its clock from zero, nothing kept); the same kind *remade*
  (a setting, a hot reload, a placed file) gets a clock from zero too, the camera kept; the world's next tile, the
  city's next interior and a workshop's edit *continue* (clock, camera and history kept). What the renderer holds that
  names a scene's contents (a pick, a drag, a flight, a script's `onFrame`) is in `SceneSession`, dropped by the
  change; a scene's behaviour hears `leaving` and `entered`. Physics takes at most 20 steps a frame in the app
  (`Renderer.stepsPerFrame`; a benchmark's still replays at once): a jump of the clock catches up over frames and the
  log says so (`Physics: … steps behind`). Until October 2026 the clock ran on through switches and remakes, a scene's
  physics replayed from zero to it in its first frame (the GPU's muscles: 3-8 s a minute or two in), the frame's
  Metal 3 work behind it timed out (`ErrorTimeout`), and so did every frame's after it.
  `.claude/skills/scene-switching/scripts/switches.py` checks all of this in a headless app (a tour of every scene,
  the heavy pairs, switches mid-load, remakes, jumps, stale pictures).
* **Compiling shaders**, at launch and after R.
* **Streaming in:** what keeps coming once the scene is in. Texture levels and virtual geometry's BLASes over its cuts
  while the new scene settles, for 20 s at most (later, as the camera moves, they stream without showing);
  an HDR sky image, the noise tiles and shader variants whenever they are being made.

### The debug window

I or ⌘I shows it (it reopens at launch if it was open at quit). Everything refreshes twice a second; the graph, every frame.

* **Frame:** resolution, frame rate and GPU time, and a graph of the last 300 frames' GPU time (blue) and CPU frame interval (orange: the time between frame starts, so it includes waiting for the display), with their current, average and maximum and guides at 60 and 30 fps.
* **GPU pass timings** lists each pass's GPU time, averaged over half a second. Each pass then gets its own command buffer, as in a benchmark, whose GPU start and end Metal 4 reports, and they run one after another (independent passes such as ReSTIR and fog would overlap and the sum come to more than the frame). The radiance cascades also no longer overlap the denoiser, so the frame is a little slower while it's on. The Metal 3 work between the frame's command buffers (MetalFX, the refits) shows under its own pass's name; what isn't timed (the streamed textures' mapping updates) shows as "other", the frame's GPU time minus the timed passes. It stops while the window is closed.
* **Scene:** instances (how many are virtual geometry), triangles over the non-virtual instances, lights by kind, whether the light table is on (more than 256 lights), the direct-light method Auto picked and the GI method.
* **Virtual geometry** (scenes with glTF models). With per-instance BLAS (the default): the meshes, the triangles traced this frame against the finest level's count (the cut's share), the clusters in the cut, the BLAS memory, the rebuilds (total and per second: each happens when an instance's cut changes, on a background thread and Metal's build queue) the last one's time, the last cut's time and how many instances it skipped as unchanged, and whether the LOD is frozen.
  * A graph of the last 512 frames: the cut's time (line), the BLASes swapped in per frame (bars), the triangles in the cut and the BLAS megabytes (lines), each scaled to its own maximum, which the legend prints.
  * A probe at the crosshair, while a geometry debug view is shown: the instance, cluster, group and level it hits, the cluster's error and its parent's in pixels against the pixel error, the distance, and whether it is a back face. Aim at virtual geometry to read it.
  * A table of the nearest 64 instances, one row each: name, distance, clusters, triangles, the finest level's triangles, the levels, waited, slack, rebuilds, BLAS megabytes, gather time and faults. Click a heading to sort.
  * A "cache resident" line, shown when a mesh's cache pages are under 99.5% in memory (after an eviction, say).
  * Controls: the Geometry error slider (the pixel error), the Wait rule checkbox with its share and passes, the View popup (the final image and the geometry debug views), and Force re-cut. The lab's own: Booth (a bookmark popup), Instances (the field's count, with a stepper) and Evict cache.
* **Texture streaming:** resident megabytes against the budget, mip levels mapped, and megabytes uploaded since launch.
* **Memory:** what the GPU has allocated, and the working-set limit.
* **Ray queries:** turning the counters on recompiles the shaders with `RT_STATS` (a few seconds in the background, as with R); tracing is slower while they're on, since every triangle is then non-opaque. Then: rays per frame, and per ray the triangle candidates and the box candidates Metal's traversal handed the ray queries. Metal can't count its nodes: the candidates are what the counters can see of its work. They match what a benchmark with `METALRENDERER_RT_STATS=1` prints for the same view. The window reads the GPU's counters every frame and shows the increase, since a reset from the CPU doesn't stick while frames are in flight.

### Scene settings

| Setting | Default | Effect |
|---|---|---|
| Scene | Cornell room | Cornell room (5 objects, 2 moving, 3 lights), the stress test, the Gallery of glTF models in `Assets/`, or one of the light demos, the Misty hall and the Light lab (see below). Switching rebuilds the geometry and acceleration structures in the background, and picks that scene's fog and sky defaults (and resets the GI method to radiance cascades). Reset to Defaults also uses the current scene's. The gallery's first load builds its geometry and texture caches (about a minute for 11 models); later loads take seconds. |
| Objects | 400 | Stress test: props in the building, about 60% of them moving at 400 (see "The stress test" below). Applied when you release the slider. |
| Lights | 32 | Stress test: ceiling fixtures and lights that travel, 1 to 16384. Their total power stays the same, so the brightness barely changes; above 256 they also shrink. Night market: festoon bulbs, 4096 by default. |
| Characters | 2048 | Crowd: how many characters appear in the square, 1 to 131072. Applied when you release the slider. |
| Poses | 64 | Crowd: how many poses the GPU animates each frame; every character shows one of them. More poses, fewer characters in step with each other. |
| Detail level | 3 | Crowd: the mesh the poses are skinned at. 0 uses the full mesh. At level 3 the service robot has 602 triangles and the articulated robot has 1,518. |
| City seed | 1 | City: which city is built, 0 to 999 (the same setting as the plants' seed, `seed`). Applied when you release the slider, as the others below. |
| City blocks | 4 × 4 | City: blocks along each side of the street grid, 1 to 10. |
| Building style | Mixed districts | City: every style by district, or one of them everywhere (old town, residential blocks, warehouses, office towers, modern mid-rise). |
| Lit windows | 35% | City at night, Open world: the share of windows with a light behind them, on at night. |
| Rooms behind windows | 15% | City: the share of windows with a room behind the glass instead of a blind, 0 to 50%. |
| Generated textures | On | City: brick, plaster, concrete, tile and paving textures. Off: flat colours. |
| Virtual geometry | On | Big glTF meshes as level-of-detail cuts, each traced through a BLAS of its own. Off: full-detail meshes. |
| Geometry error | 1 px | The cut's allowed geometric error in traced pixels. 0.5 px: about 2× the triangles, closer to full detail; 2 px: half. Changes apply within a few frames. |
| Freeze LOD | Off | Keeps the cut chosen for the camera position at the moment it was turned on (title: "LOD frozen"). Fly up to a model to see the coarse geometry it gets from far away; turn it off and it refines within a few frames. |
| Specular | On | GGX specular for glTF materials (direct and reflections). Off: diffuse only, and no reflection pass. |
| Emissive surfaces are lights | On | Emissive geometry is sampled for direct light, with shadow rays, and lights GI through its light map. Off: it only lights what GI rays happen to hit, as before (radiance cascades ignore it entirely). Toggling it rebuilds the scene. |
| Direct light | MegaLights | MegaLights (the default): tile light lists and the light tree, a few shadow rays a pixel (see "MegaLights" under "Many lights"). Sampled: a light grid and a light table, one shadow ray a pixel (see "Many lights"). MegaLights falls back to Sampled above 65,535 lights or with more than 2 suns. |
| Candidates | 8 per ray | Sampled: candidates per ray from the light grid and table, plus one per sun. |
| Rays | 1 | Sampled: shadow rays per pixel. Four add under 1 dB for about 1 ms at 640×400. |
| Light samples | 3 | MegaLights: shadow rays per pixel, the suns' aside. Four add up to 0.35 dB (most at 4096 lights) for about 0.3 ms. |
| From the light tree | 1 | MegaLights: how many of them the light tree draws (the far field); the rest come from the tile's list. |
| Guide by visibility | On | MegaLights: lights the tile saw lit last frame are picked more often. |
| Tile list capacity (advanced) | 128 lights | MegaLights: the lights a 16×16 tile lists; those past it are left to the tree. 256: about 0.2 dB more at 1024+ lights for 0.25 ms. |
| Reach cutoff, Partition list / tree, Unseen light weight (advanced) | 0.002, On, 0.25 | MegaLights: where a light's reach ends (in exposed light), whether each light comes from one strategy (off: MIS between list and tree, dearer), and the weight of a light the tile didn't see lit. |

#### The stress test

A 40 × 8 × 40 m building in four zones round a cross-shaped aisle: a **warehouse** (pallet racks, an overhead conveyor, forklifts, carts, pickers) and a **factory floor** (two conveyor loops, robot arms, machines, gantry hoists) behind safety barriers at the back; a two-level **parking garage** (a deck on columns, a ramp, parked and circling cars) and an open-plan **office** (desk islands, chairs, people, delivery robots, glass meeting rooms) behind walls at the front. Its front wall has a garage entrance, a door and a window band to the sky. The default camera looks down the aisle from high over its front.

* **Objects** are props, one instance each: cartons in the rack slots, parcels and parts on the conveyors, vehicles, machines, desks, chairs, people and drones. A kind with fixed places (slots, bays, desks, lanes) takes no more than it has, and its share goes to the kinds with room left; drones (in each zone's airspace) always have room. About 60% move up to 400; at 2000 the racks hold 1256 cartons and 355 drones fly, and a third move. 0 leaves the empty building.
* **Lights** are exactly as many as asked, of the same total power: light j is in zone j mod 4, and every other one of a zone's is a ceiling fixture (high-bay spots, fluorescent tubes, LED panels, a few flickering) and the others travel (forklift and car headlights, cart and robot beacons, hoist spots, weld glows at the arms' grippers), each riding the vehicle, arm or hoist of the same slot. No prop glows, so these are all the scene's lights.
* Whole-frame GPU ms on an M1 Max (radiance cascades, MetalFX's denoiser 3× from 640×400, the custom BVH, since removed; `METALRENDERER_BENCH=stress` with `METALRENDERER_BENCH_SPLIT=0`):

  | 400 objects | 1 light | 4 | 8 | 16 | 32 | 64 | 128 | 256 |
  |---|---|---|---|---|---|---|---|---|
  | GPU ms | 6.64 | 10.73 | 11.38 | 13.71 | 15.35 | 16.67 | 18.10 | 20.54 |

  | 32 lights | 0 objects | 100 | 400 | 1000 | 2000 | path traced (400) | camera move (400) |
  |---|---|---|---|---|---|---|---|
  | GPU ms | 12.24 | 13.88 | 15.35 | 15.89 | 27.35 | 35.41 | 14.18 |

  Quality at 640×400 against the converged references (`METALRENDERER_BENCH=stressq`, `Tools/eval/stress.py`): direct light 29.4–29.5 dB still and moving at 32 lights, 27.4 dB at 128; the final image against an 8-bounce path-traced reference 25.7 dB with radiance cascades, 27.7 dB path traced; MetalFX's denoiser at 3× against supersampled frames 29.3 dB (albedo) and 26.9 dB (direct light).

  Sampled lights and their light grid, accumulated, are checked against tracing every light with `METALRENDERER_BENCH=sampledcheck`.
* `METALRENDERER_BENCH=stressdemo` records its demo: a 58 s tour (the overview, down a warehouse aisle, the factory's walkway, the office, the garage's upper deck) along a camera track with the showcase's lens, as a 30 fps JPEG sequence; `.claude/skills/offscreen/scripts/video.sh -m stressdemo -o demo.mp4` makes the mp4.
* Every run builds the same building (seeded). It replaced a 20 × 6 × 20 m hall of floating and bouncing cubes and spheres lit by drifting sphere lights in October 2026: the figures in this README quoted for "the stress hall" or "the stress scene" were measured in that hall, unless a table says otherwise.

### Light types

Each light demo is procedural, so it loads at once. Each demo scene shows one light type, and every light in it moves, sweeps or flickers.

| Type | Shape and units | Diffuse | Specular | Demo scene |
|---|---|---|---|---|
| Sphere | Sphere of radius r; intensity I (power 4πI) | Exact for a sphere above the horizon | Representative point (Karis 2013) | Cornell, gallery (the stress test has spheres, spots, tubes and rects) |
| Spot | A sphere light with a smooth falloff between an inner and an outer cone | As the sphere × cone | As the sphere × cone | **Spot lights**: a stage with six coloured spots sweeping their beams |
| Sun | Direction and angular radius (0.27°); irradiance E | E cos / π | Reflection vector clamped into the sun's disc | **Sun and sky**: a courtyard and a room lit only through its windows, with a one-minute day cycle that also changes the sky colour |
| Rect | One-sided panel; radiance L | Exact polygon form factor (Lambert), clamped at the horizon | Representative point on the rect | **Area lights**: softboxes, a ceiling strip and a window panel over a roughness ramp of glossy spheres |
| Tube | Capsule of length ℓ and radius r: a cylinder of uniform radiance with the power of a sphere light of intensity I | Exact line integral for a Lambertian cylinder, clipped to the horizon | Nearest point of the segment to the reflection ray, then sphere | **Tube lights**: a garage with fluorescent tubes and neon (one flickering) |
| Emissive mesh | Any geometry with an emissive material, textured or not | One triangle per pixel, picked by emitted power, one shadow ray, denoised by SVGF | Seen by the reflection rays | **Emissive meshes**: a dark room with neon letters, a glowing orb, a screen and a spinning ring of coloured cubes |

**Mixed lights** has every type at once: a living room at dusk with:
* a low sun through the window;
* a ceiling panel;
* a desk spot lamp;
* a tube under a shelf;
* a TV screen;
* a floor lamp.

How the types fit the existing pipeline:
* **Shared helpers.** Every type answers the same five questions in `Shaders/Lights.metal`:
  * `lightUnshadowed`: diffuse light, which is also each light's picking weight;
  * `lightShadowTarget`: a random point of the light, for the shadow ray;
  * `lightSpecular`;
  * `lightMapVisibility`.
  Every kernel goes through these, so MegaLights, Sampled and all three GI methods work with any mix of types.
* **No cost for unused types.** A light's type is packed next to its shadow-denoiser group, and the pipelines are specialised (a Metal function constant) for the scene's set of types. A scene with only sphere lights compiles to the old code and runs at the old speed. Switching to a scene with a new set of types re-specialises the pipelines, which takes about 1.5 s the first time.
* **Emissive meshes.** Sampled and MegaLights draw their triangles from the light table. The accumulated references take a separate path:
  * Each emissive instance becomes one light, with a bounding-sphere-and-normal proxy. The proxy is used for its light map in GI.
  * `meshLightsKernel` (references only) picks one triangle per pixel and casts one shadow ray to it; the references add its result.
  * GI rays ignore those surfaces' emission, as they ignore the light spheres, so their light isn't counted twice.

Costs at 960×600 on an M1 Max, measured with surfel GI (since removed):

| Scene | GPU time |
|---|---|
| Spots | 5.0 ms |
| Sun | 4.1 ms |
| Area | 7.6 ms |
| Tubes | 9.4 ms |
| Emissive | 8.2 ms |
| Mixed | 11.7 ms |

* **Rect lights:** four of them cost 3 ms of trace time, for their form factors and shadow rays.
* **Mesh lights:** the mesh-light pass costs 1.5–2.4 ms, mostly its shadow ray.

### Light lab

The Light lab is for chasing lighting bugs. Each edge case sits alone in its own booth, so it can be jumped to, looked at
frozen and scored. The booths are light-tight (thick walls, baffled doorways), so light that gets from one booth into
another, or into the dark corridor, is a bug.

* **Layout:** one closed hall. A dark corridor runs through it, with booths on both sides: 23 hall booths of 4 × 3 × 4 m
  (numbers 1 to 22 and 26). The corridor's far end opens through a baffled door into the **yard**, an open checker floor
  under a sun and the sky, with booths 23 to 25 along it.
* **Look:** a neutral test lab. Mid-grey walls, a checker floor, grey cards (reflectance 0.03, 0.18, 0.5 and 0.9), a colour
  chart and a number sign above each door.
* **Booths:** the catalog is `LightLab.booths` (`Sources/Game/Scene/Builders/LightLab/LightLab.swift`). Names and numbers
  as the panel shows them:

| # | Booth | Group | What it catches |
|---|---|---|---|
| 1 | Sphere sizes | Light types | Tiny-light sampling, proxy size |
| 2 | Near field | Light types | Singularities, fireflies, the clamp |
| 3 | Spot cones | Light types | Cone edges and falloff, the cull's cone bounds |
| 4 | Rects | Light types | One-sidedness, solid-angle sampling, reach |
| 5 | Tubes | Light types | The capsule's sampling |
| 6 | Dynamic range | Light types | RIS imbalance, the firefly clamp |
| 7 | Cascade reach | Light types | Emitters around the cascade size, the cascade cut's split (double or missing light) |
| 8 | Contact | Shadows | Ray epsilons, contact shadows |
| 9 | Penumbra ramp | Shadows | Penumbra width, noise in soft shadows |
| 10 | Leaks | Shadows | Leaks through walls, corners and gaps; self-intersection |
| 11 | Tinted glass | Shadows | Tinted shadows through glass, in both modes |
| 12 | Cut-outs | Shadows | Alpha-tested shadow rays |
| 13 | Terminator | Shadows | Shading against the geometric normal |
| 14 | Roughness ramp | Materials | Highlight sampling, mirror highlights |
| 15 | Sheen and brushed | Materials | Sheen and anisotropic lobes, in both modes |
| 16 | Hair and skin | Materials | The hair lobes |
| 17 | Albedo extremes | Materials | Energy, colour bleeding |
| 18 | Mirror and glass | Materials | Lights seen in a mirror and through glass |
| 19 | Light grid | Counts & motion | Culling, the light tree, the fallback (its count is the variant's) |
| 20 | Cluster | Counts & motion | Tile capacity overflow, the cutoff |
| 21 | Movers | Counts & motion | Ghosting, disocclusion, guide history (motion on) |
| 22 | Blinkers | Counts & motion | Blinking lights, history rejection (motion on) |
| 23 | Sun shadows | Yard | Sun sampling, the sun guide under MetalFX |
| 24 | Window room | Yard | Tint through a window, GI from the sun |
| 25 | Suns | Yard | Multiple suns, the fallback (three in the Three suns variant) |
| 26 | Bounce room | GI | GI from direct light alone |

* **Variants:** the Lab variant popup in the scene section of the panel (env `METALRENDERER_LAB_VARIANT`), each one remaking
  the scene. Normal (under 256 lights in all: no light table, and the references trace every light); Light table (about
  600 lights: the light table is on, the references still exact up to 1024); Dense (16k: 16384 lights in booth 19);
  Over limit (70k: past 65535, falls back to Sampled); Three suns (three suns in the yard, falls back to Sampled).
* **Motion:** the Lab lights move check (env `METALRENDERER_LAB_MOTION`), off by default. Off, every light stays at its
  start pose. On, the moving lights of booths 21 and 22 move. The `lightlabq` benchmark turns it on for those two booths.
* **Bookmarks:** each booth has one, named by its number and name (`07 Spot cones`) and grouped by its group. The first
  is booth 1. They take the camera to the booth:
  * the Bookmarks popup in the panel's scene section, grouped, which moves the camera on choice;
  * the `go_to_bookmark` tool of the `metalrenderer` MCP server (`name`), or `Tools/script.py --send '{"bookmark": "7"}'`
    from a shell. A name is matched exactly (any case), then by its number (`"7"` is `07 Spot cones`), then by prefix,
    then anywhere in the name;
  * the benchmarks, through `Config.at("7")`.
* **Benchmarks:** `METALRENDERER_BENCH=lightlab` scores the direct light of each booth built alone (bias and leaks), and
  `METALRENDERER_BENCH=lightlabq` scores each booth in the full hall in realtime (MegaLights and Sampled, under MetalFX and
  SVGF). One booth or group: `METALRENDERER_BENCH_ONLY=lab09` (or `shadows`, `lab07|lab09`). The modes, the scores and the
  contact sheet are in `Tools/eval/README.md`, "The Light lab".
* **Adding a booth:**
  1. Take the next unused number (27 is the next). A number is never reused, so bookmarks, scripts and benchmark names
     keep meaning the same booth.
  2. Add a `LabBooth` entry to `LightLab.booths`, with its number, name, group and checks (`.direct`, `.gi`, `.specular`,
     `.denoise`), in number order.
  3. Write its builder in the group's file: `LightLab+Types.swift`, `+Shadows`, `+Materials`, or `+CountsYard` (the GI
     booth, 26, is in `+CountsYard`). Its place comes from `LightLab.frame(number)`.
  4. Keep to the light budget in the catalog's comment (at most 4 lights, unless it is booth 19 or 20), so the normal
     variant stays under 256 lights. The hall has 12 columns; the one free place is column 11's north side.

### Many lights

With hundreds or thousands of lights, a loop over every light per pixel costs in proportion to the light count, and the light maps trace one map per light. Sampled lights (`Shaders/SampledLights.metal`) and MegaLights (`Shaders/MegaLights.metal`) replace both with work that doesn't depend on the light count.

* **Light table** (`LightTable.swift`). Built once per scene: every analytic light but the suns, plus every emissive-mesh triangle, in a Vose alias table weighted by nominal power, mixed with 10% uniform probability so a dim light close to a pixel still gets picked. It sits after the lights in the per-frame light buffer. Moving and flickering lights change only the target function, never the table. Up to 2 suns are drawn separately, one candidate each per pixel, combined by multiple importance sampling.
* **Light grid** (ReGIR, Boksansky et al. 2021; `regirBuildKernel`). The table knows power, not position: in a 64 m street most of a pixel's table draws are bulbs tens of metres away. So every frame the GPU rebuilds a camera-centred world-space grid of light reservoirs from the current lights: 2 levels of 16³ cells (1 m and 3 m cells, 16 m and 48 m across), 32 reservoirs per cell, each the pick of 8 table draws by an orientation-free target (luminance toward the cell centre over the squared distance, clamped to the cell's half diagonal; cosines, cones and facing dropped, so it's positive for every light that could reach the cell, which keeps a draw from it unbiased), stored with its W. That's 262k reservoirs (4 MB) built in 0.65 ms, whatever the light count, and nothing on the CPU: moving, swaying and flickering lights are simply in next frame's grid. The grid's origin is jittered by up to a cell every frame. It is bound with the scene, so the secondary hits (the path tracer's next-event estimation, the cascades' and ReSTIR GI's hits, the reflections' hits) draw all but one of their RIS candidates from it, and the fog resamples 3 grid and 1 table candidates (plus the suns) by their unshadowed in-scatter in place of its weighted loop over a 32-light subset, which also made the fog pass cheaper.
* **Sample and target.** A sample is a light element and a point on it. The target function is the luminance of the sample's unshadowed diffuse plus specular light at the pixel.
* **`sampledLightsKernel`**: per ray, 8 candidates plus the suns, resampled by the target: 6 from the grid, the rest from the table, each weighed by its source. Then one shadow ray. Nothing is kept between frames or pixels.
* **Denoising.** The output is radiance, not per-light visibility, so MetalFX's denoiser or SVGF filters it. Direct specular goes into the reflection pass.
* **Above 256 lights**, the shaders are specialised with a light-table flag (`LIGHT_TABLE`):
  * the light maps are off (one per light would cost N·32² rays, and more than 2048 can't be allocated);
  * GI's direct light at secondary hits (cascades, path-tracer bounces) and the path tracer's next-event estimation draw 8 candidates from the table, with one shadow ray;
  * the sky pixels draw only the suns' discs.
* **Night market** (`Scene+Lights.swift`): a 64 m street with 32 festoon strings (a quarter of them chasing), 80 swaying lanterns, 40 stall canopies and about 60 windows as rect lights (some flickering), 24 neon signs as emissive meshes (10k triangles), 60 walking shoppers and a moon, in light fog.

Direct light in the stress hall (M4 Max, 640×400, one denoised frame against accumulated references; `METALRENDERER_BENCH=manylightsq`, `Tools/eval/manylights.py`). Times are the whole frame's GPU.

| Lights | Method | GPU ms | Still | Flicker | Moving | Mean |
|---|---|---|---|---|---|---|
| 32 | Sampled | 1.51 | 27.75 dB | 0.92 | 27.39 dB | 1.00 |
| 128 | Sampled | 1.56 | 26.71 dB | 1.25 | 26.38 dB | 1.00 |
| 1024 | Sampled | 1.53 | 26.33 dB | 1.35 | 25.89 dB | 0.98 |
| 4096 | Sampled | 1.83 | 28.50 dB | 1.46 | 28.34 dB | 0.97 |

ReSTIR DI, removed in November 2026, took 4.8–5.7 ms in the same runs, scored 27.1–30.5 dB still and had about half the flicker (0.53–0.81). More rays barely help sampled lights: four add 0.1–0.6 dB for about 1.1 ms. Measurements elsewhere in this file that name ReSTIR DI or ReSTIR GI are from before that.

* **The light grid in the Night market** (4096 bulbs, 640×400, against accumulated references; `METALRENDERER_BENCH=marketq`, measured with ReSTIR DI):
  * Direct light: the candidates alone, 64 frames averaged, score 35.3–35.8 dB from the table and 38.1–38.2 dB from the grid; after reuse and SVGF, a still frame scores 32.9–33.1 dB from the table and 33.3–33.6 dB from the grid, with the same flicker. In the stress hall, whose equal lights fill the room, the grid changes nothing (±0.1 dB).
  * Indirect light alone (view 6, against a 2048-frame path-traced reference): a denoised path-traced frame 29.6 → 30.0 dB, a cascades frame 28.7 → 29.2 dB; 256 raw path-traced frames averaged 26.4 → 27.2 dB, mean 1.03 → 1.01.
  * The fog's scattering alone (view 14, against the per-pixel reference march): the froxel grid 39.7 → 40.7 dB, the march itself over 128 frames 41.7 → 43.6 dB, mean 1.00 either way. What mattered: without the per-candidate cell jitter, every pixel of a cell drew from the same 32 reservoirs, and the grid scored 0.8–1.0 dB *below* the table in both scenes (correlated candidates reuse badly); 16 reservoirs per cell lose 0.8 dB; a third level (144 m) or 16 draws per reservoir add nothing a 640×400 frame can show for twice the build.
* **Unbiased:** accumulated sampled lights, from the table and from the grid, match tracing every light in every light-type scene (rect, tube and sphere lights and their emissive-mesh twins, spots, tubes, area, emissive, mixed, the stress hall): mean brightness 1.00, 39–65 dB (`METALRENDERER_BENCH=sampledcheck`).
* **Night market** (4096 bulbs, the default look, MetalFX 3× from 640×400): the whole frame takes 3.41 ms, against 6.51 ms with ReSTIR DI. Direct light alone against the accumulated reference (`marketq`, SVGF): 30.13 dB still with flicker 0.99, against 33.05 dB and 0.51.
* **Quality at low light counts.** Sampled lights' noise is in the radiance itself, so the denoiser blurs it. The picker removed in November 2026 filtered only each light's visibility, which kept shading sharp: at 32 lights it scored 29.4 dB still against Sampled's 27.8. MegaLights, the default, scores 29.1 dB there with half the flicker.

#### MegaLights

The default direct-light method, after Unreal Engine 5.5's MegaLights (Direct light: MegaLights, `METALRENDERER_DIRECT=megalights`, the default; `Shaders/MegaLights.metal`, `Renderer+MegaLights.swift`). It runs in place of `sampledLightsKernel` and writes what it writes, so the rest of the frame is Sampled's (SVGF or MetalFX's denoiser, the reflections' specular). It was first built in October 2026, removed with the Unreal-style features (PR #78), and brought back and made cheaper in November 2026.

* **`megaLightsCullKernel`**: a 16×16 threadgroup a 16×16-pixel tile. The tile's depth range, then every light whose reach (where its unshadowed light, exposed, falls below the cutoff) touches the tile's frustum slice goes into its list, sorted by index (128 lights at most).
* **`megaLightsSampleKernel`**: again a threadgroup a tile, which first loads the tile's lights into threadgroup memory with each one's reach, a bound (intensity, bounding sphere) and its shape (a spot's cone, a rect's facing). Each pixel then picks 2 lights from the list by a cheap weight: intensity × the cosine widened by the bounding sphere / πd², × the spot's cone, 0 behind a rect. It is above 0 wherever the light's own light is, so with the same weight in the pdf nothing is biased, and it costs a few flops where the exact light (rect and tube integrals, GGX) cost the pass two thirds of its time. One more light comes from the light tree (`LightTree.metal`, the path tracer's, its leaves weighed by their bounds here), and each sun once. By default each light comes from one strategy: the list owns its lights in reach, and the tree's leaves weigh those 0. One shadow ray each.
* **Guiding:** each tile keeps a 128-bit hash of the lights it found lit, and next frame its pixels weigh the others by 0.25.
* **Unbiased:** `sampledcheck`'s mean is 1.00 for every light type, with the partition on and off.
* **Over 65,535 lights** (the lists' 16-bit indices) or more than 2 suns (the tree leaves them out), the frame uses Sampled.

Against Sampled (M4 Max; quality from `manylightsq`/`marketq` at 640×400 with SVGF, still dB / flicker; time is the pass in the default look, MetalFX 3× from 640×400, release build):

| Lights | Sampled | MegaLights | Sampled pass | MegaLights pass | Frame, Sampled → MegaLights |
|---|---|---|---|---|---|
| 32 | 27.74 / 0.88 | 29.13 / 0.45 | 0.40 ms | 0.57 ms | 4.23 → 4.54 ms |
| 128 / 256 | 26.67 / 1.14 (128) | 27.49 / 0.68 (128) | 0.41 ms (256) | 0.92 ms (256) | 4.59 → 5.12 ms (256) |
| 1024 | 26.47 / 1.37 | 26.69 / 1.08 | 0.43 ms | 1.08 ms | 3.96 → 4.60 ms |
| 4096 | 28.81 / 1.39 | 29.10 / 1.10 | 0.49 ms | 1.23 ms | 4.25 → 5.13 ms |
| Night market, 4096 bulbs | 30.09 / 0.95 | 32.18 / 0.61 | 0.35 ms | 0.79 ms | 3.51 → 4.03 ms |

* **Through MetalFX's denoiser** (`megalights metalfx`) it gains 2.4 dB over Sampled at 32 and 128 lights and 0.2 dB at 1024 and in the market, but loses 0.9 dB at 4096 lights (20.07 against 20.93): there the 128-light lists overflow and more of the light comes from the noisier tree. 4 samples and 256-light lists don't lose there, for about 0.6 ms more.
* Its raw frames have heavier tails than Sampled's: 64 of them averaged without the firefly clamp score 31.5 dB in the market against 37.7.
* What the optimisation took, at 1024 lights: the exact weights 3.75 ms → the tile's lights in threadgroup memory 3.39 → the cheap weight 1.69 → bounds at the tree's leaves 1.61 → 3 samples and 128-light lists 1.08.

### Volumetric fog

The fog is a participating medium with single scattering. It has two parts:
* **Height fog:** exponential above a base height, constant below it.
* **Local fog volumes:** up to 8 per scene. Each is a box or a sphere, with its own density, albedo, edge softness, height falloff and noise, and it can move.

A tiling 3D noise texture (three octaves of gradient noise, 64³) drifts with the wind and breaks both into patches. Light scatters with a Henyey–Greenstein phase function. Its anisotropy sets how much brighter the fog is looking toward a light. Every light type scatters with ray-traced shadows, including emissive meshes, and an ambient term (the sky colour × a factor) stands in for indirect light.

**Camera view.** The fog lives in a froxel grid: camera-aligned voxels of 8×8 traced pixels by 64 slices, spaced exponentially from 0.2 m to the fog's distance. Each frame:
1. **`fogInjectKernel`** lights one random point in each froxel.
   * The point is kept in front of the surface its pixel sees, so light from behind walls and above ceilings doesn't leak into the froxels that straddle them.
   * It picks one light, mostly by its unshadowed light × the phase function and 10% of the time uniformly. The uniform share keeps lamps from being picked too rarely where an unshadowed sun dominates the weights; rare picks show as speckles.
   * It traces one shadow ray. The analytic optical depth of the fog toward the light dims the result: closed form for the height fog, overlap length for the volumes. For the sun, that depth is taken only to the edge of the scene's bounding sphere, so fog and surfaces get the same sunlight.
   * The result is blended into last frame's grid, reprojected (10% new).
2. **`fogIntegrateKernel`** accumulates in-scattered light and transmittance front to back along each froxel column. It uses an energy-conserving step (Hillaire 2015).
3. **The composite** reads both at each pixel's depth and applies them before tonemapping. With a temporal upscaler, the lookup moves by the frame's jitter scaled to one froxel, so the upscaler smooths the grid's steps.

**Reflections.** Reflection rays are dimmed by the analytic transmittance. In-scattered light comes from one point at a random distance along the ray, lit by one light sample with one shadow ray; the reflection denoiser removes its noise.

**Accuracy** (`METALRENDERER_BENCH=fogcheck`, against the per-pixel reference). This is direct light only at 960×600. The grid matches the reference except for blur finer than a froxel.

| Scene | Scattering: mean light | Scattering: PSNR | Final image: mean | Final image: PSNR |
|---|---|---|---|---|
| Misty hall | +0.3% | 34.5 dB | +1.8% | 32.9 dB |
| Spot lights | −0.3% | 43.4 dB | +1.4% | 38.7 dB |
| Sun and sky | −1.4% | 48.6 dB | −0.1% | 42.0 dB |

| Setting | Default | Effect |
|---|---|---|
| Fog | per scene | On in the Misty hall and in the spot, sun, tube, emissive and mixed demos. Off in the Cornell room, the stress test, the gallery and the studio. |
| Density | per scene | The height fog's extinction at and below its base height, from 0.002 to 0.3 per metre (0 leaves only the volumes). |
| Height falloff | per scene | How fast the height fog thins with height, per metre. |
| Forward scattering | per scene | Henyey–Greenstein g, from −0.3 to 0.9. Higher values make shafts and beams brighter when you look toward their light. |
| Ambient light | per scene | The sky colour × this lights the fog evenly. |
| Noise | per scene | How much the drifting noise breaks up the height fog. |
| Distance | per scene | The froxel grid's far end, from 10 to 150 m. Fog stops accumulating beyond it, including on the sky. |
| Haze beyond | 0 (Open world: 0.4) | Beyond the grid the height fog goes on at this share of its density, to the surface or, on the sky, without end: in closed form along the camera ray, lit like the grid's far half (what was scattered in there per unit of light taken away). It hides where a large scene ends. 0 = none. |
| Local fog volumes | On | The scene's volumes: ground mist in the hall and the garage, haze over the stage, a glow around the orbs, dust in the sun scene's room. |
| Fog in reflections | On | One more shadow ray per reflection pixel. |
| Lights scatter in it | On (Open world: off) | Off: only the sun (or the moon) and the sky light the fog, not the scene's other lights. A froxel takes one light sample a frame: among a city's thousands of lamps and windows that scatters in blotches. |

The view menu's last entry, "Fog scattering", shows the fog's in-scattered light alone.

**The Misty hall** is a long stone hall built for the fog:
* a low sun beyond the far wall shines in through three tall mullioned windows, toward the camera, and swings slowly;
* a searchlight high on the left wall sweeps the right half of the hall;
* mist pools over the floor around a lantern;
* a glowing orb sits in its own cloud.

Fog pass cost on an M1 Max (the fog passes don't depend on the GI method):

| Scene | 960×600 | 640×400 (the default, 3× upscaled) |
|---|---|---|
| Misty hall | 1.6 ms | 0.76 ms |
| Spot lights | 0.66 ms | 0.48 ms |
| Sun and sky | 0.32 ms | 0.19 ms |
| Tube lights | 1.2 ms | 0.61 ms |
| Emissive meshes | 2.1 ms | 1.0 ms |
| Mixed lights | 0.66 ms | 0.34 ms |

The cost follows the froxels in front of the surfaces and the lights' sample paths. Emissive meshes are dearest: 18 mesh lights, each sample a triangle pick. Fogged reflections add up to 0.8 ms at 960×600, on the stage, whose floor is glossy everywhere. With fog off, frames are unchanged and cost the same.

**Limitations:**
* Fog doesn't dim the light that reaches surfaces.
* GI rays ignore the fog; its only indirect light is the ambient term.
* There is no multiple scattering.
* Shafts and beams narrower than a froxel (8 traced pixels) are blurred.
* A froxel that contains a point light averages its very bright core, so the source looks like a small square glow.

### Sky and clouds

The sky is one texture, read wherever the sky is seen: camera rays, GI rays (all three methods), reflection rays and the fog's ambient light.
* **Layout:** each hemisphere is an equal-area square, 1024² with mips: Shirley–Chiu's concentric map, then Lambert's. A texel is about 0.14°, roughly a traced pixel at 640×400.
* **Updates:** `skyKernel` redraws a sixteenth of the texels each frame. It dispatches only those, so no SIMD lanes idle. A scene switch or settings change redraws them all (but not the Open world's next scene around the camera: its sky is the same sky).
* **Sun disc:** drawn per camera pixel, darkening toward its limb and dimmed by the clouds in front of it. GI rays never see it; next-event estimation delivers the sun.
* **Constant sky:** scenes with a constant sky skip all of this and render exactly as before.

**Atmosphere** (Hillaire 2020):
* **Model:** single scattering in an Earth-sized atmosphere (Rayleigh, Mie, ozone), marched in 20 steps per texel. It is lit through a transmittance table and has a multiple-scattering table; both are computed once.
* **Sun light:** `Atmosphere.swift` computes the transmittance toward the sun on the CPU, and the sun light's colour follows it. In Sun and sky, the day cycle now colours itself, as do the valley's mornings and evenings.
* **Exposure:** it is fixed, so the valley's sun stays at least 10° up; below that the sky is 20–50× darker than at noon. (The Open world's sun does set: there its light is turned up as it sinks, see "The day and the night" under "Open world".)
* **A second source:** the atmosphere can be lit from two directions at once (`SkyParams.glow`, a second march of a texel's 20 steps while it is set). The Open world uses it at dusk and dawn: the moon is the light, and the sun under the horizon still lights the sky.
* **Stars** (the Open world's night): one texel in 500 of the upper hemisphere, most of them faint, dimmed toward the horizon. They are in the texture, behind the clouds, a texel (0.14°) across.

**Clouds** are a spherical shell, by default 1.5–3 km up (the valley's are lower and smaller). Their shape:
* coverage from a slow 2D field;
* a height profile: rounded bases, thinning tops;
* Perlin–Worley base noise, eroded by Worley detail (Schneider 2015).

The noise is tiling 3D textures, generated once on the GPU with mips. Each sample reads the level that matches the march's step length. Long steps toward the horizon would otherwise alias the tiled noise into streaks, so the fine erosion fades out where it can't be resolved.

Clouds are lit by:
* the sun, through a 5-step march toward it, with three scattering orders (Wrenninge) and a two-lobe phase function (silver linings);
* the clear sky around them (`skyMeanKernel` averages 64 directions). Using the clouded sky instead would make clouds dark under their own darkness.

They are marched in 40 jittered steps per texel and blended into the texel's last value. They sit kilometres away, so a direction-only texture is right for a camera that moves metres.

**Cloud shadows:**
* `cloudShadowKernel` traces the clouds' transmittance toward the sun every frame, 256² over the ground around the scene.
* Every sun visibility test multiplies by it (`sunVisibilityScale`), so all paths see the same clouds: shadow rays (the direct light's too), next-event estimation, the light maps used by cascades and path-tracer bounces, and the fog.
* Real cumulus are larger than these scenes. The valley's clouds are small and low (800 m features, 700 m up) so that their shadows visibly cross it.

**HDR images** (`.hdr`, `.exr`, equirectangular):
* Open one with File > Open or drag and drop, or pick "HDR image" in the Sky popup.
* The brightest compact spot, if it outshines the sky 50 times, becomes the sun. Its direction and irradiance drive the scene's sun light, and its texels are replaced by the ring around it, so it isn't counted twice.
* The image is scaled so that sun plus sky light a level floor with about 4 units.
* The volumetric clouds can be drawn in front of it ("Clouds" with an image sky).
* With the test image the sun is found exactly where it was drawn.

| Setting | Default | Effect |
|---|---|---|
| Sky | per scene | Constant colour (indoor scenes), Atmosphere (Sun and sky, Mixed lights, Open valley) or HDR image. |
| Clouds | On | With an image sky: clouds in front of it. |
| Coverage | per scene | 0 = clear, ~0.3 scattered cumulus, 1 = overcast. |
| Cloud density | 0.03 /m | Extinction inside a cloud. |
| Cloud height | per scene | The layer's base altitude (its thickness and noise scale come with the scene). |
| Wind | per scene | The clouds and their shadows drift with it. |
| Cloud shadows | On (off in Mixed lights) | The clouds shadow the scene. |

Sky pass cost on an M1 Max (every sky texel is updated each 16 frames, so it doesn't depend on the resolution):

| Sky | Cost |
|---|---|
| Atmosphere with clouds and cloud shadows (valley) | 0.8–1.0 ms |
| Atmosphere with clouds (Sun and sky, Mixed lights) | 0.5 ms |
| Clear atmosphere | 0.23 ms |
| HDR image | 0.17 ms |

The first frame of a sky also draws the noise and the atmosphere's tables, and redraws every texel (about 10 ms, once).

**Limitations:**
* The exposure is fixed: low suns are dark.
* The camera can't fly into the clouds (the sky is direction-only).
* Cloud shadows cover a square around the scene's bounding sphere.
* An image's sun needs a sun light in the scene to land on; without one, the image still lights GI.

### The plant editor

The Plant Editor (K or ⌘E, a window of its own: `Sources/Editors/Plants/`) shapes every species of plant and makes new ones; the
**Plant workshop** scene (`METALRENDERER_SCENE=plants`, `Scene+Plants.swift`) shows what it edits. Entering the workshop
opens the editor.

* **Plants are programs** (`Sources/Plants/Program/`): Swift that calls its stages one after another, each stage's
  result a wire into the next, as the nodes of Unreal's vegetation graph are wired. The seven built-in species are such
  files (`Sources/Plants/Programs/`, compiled into the app):
  ```swift
  package enum Oak: PlantProgram {
      package static let species = Foliage.SpeciesInfo(id: "oak") { $0.name = "Oak" ... }
      package static let palette: Foliage.Palette? = Foliage.Palette { $0.sparse = 0.85 }

      package static func twig(_ p: inout PlantContext) -> Wire<Foliage.Mesh> { ... }

      package static func plant(_ p: inout PlantContext) -> Wire<Foliage.Plant> {
          let grow = p.grow { $0.cycles = 45; $0.targetHeight = 20 ... }
          let grafts = p.grafts(grow) { $0.perBranch = 2 }
          let wood = p.skeleton(grafts) { $0.thinning = 0.9 }
          let twigs = p.distribute(wood, palette: p.palette) { $0.spacing = 0.3 ... }
          let output = p.output(wood, twigs: twigs)
          return output
      }
  }
  ```
  A file `Assets/Plants/<id>.swift` is compiled when it is loaded (`PlantCompiler`: `swiftc` against the build's modules,
  about 8 s the first time in a session, then under a second; needs Xcode's tools and a SwiftPM build) and needs no
  boilerplate: a copy of a built-in file compiles as it is. A stage is `p.grow`, `p.growMore`, `p.grafts`, `p.spurs`,
  `p.carve`, `p.gravity`, `p.manualEdit`, `p.skeleton`, `p.boneReduction`, `p.leaves`, `p.twig`, `p.distribute`, `p.output`,
  `p.grass` or `p.code`.
* **The graph is that code** (`PlantGraphView`, `PlantSwift`): the editor shows the species' stages as nodes, top to
  bottom, the twig's a column of their own beside the plant's. Tab or a right-click adds a node (wired below the selected
  one), a drag from an output to an input wires them, wires go only where what they carry is taken; Delete, Cmd-C, Cmd-V,
  F frames, L lays out. Select a node and its settings are at the side (the slider tables of `PlantParams.swift`); with
  none selected, the species' colours, bark, habitat and variants. Saving writes the graph as a Swift file of the shape
  above, `// @node (x, y)` over each stage saying where it is, and the editor reads such a file back as the graph (the
  button *Swift* shows it). Comments stay. What the parser can't read as a stage's call with literal settings stays as it
  is written, a statement node that runs when the file is compiled; a *Swift Code* node holds a function on what's wired
  into it, `static func bend(_ p: inout PlantContext, _ input: PlantSkeleton) -> PlantSkeleton`.
* **Two nodes as Unreal's, no built-in uses them.** *Gravity* bends the plant once it's grown (the formula of Unreal's
  Gravity node; `Growth.Plant.bend`): each internode turns toward the pull by strength / 10, thin wood most, the turn
  carried to all beyond it; or toward each point's light. The Grower's Gravity is another thing, a sag cycle by cycle, as
  it is in Unreal. *Bone Reduction*, wired between the Mesh Builder and the Output, hangs a stem's n twigs on
  lerp(n, 1, strength) bones: nothing moves, and the wind is less exact. A shared bone turns less
  (`Foliage.Bone.swing`), so that its furthest twig moves no further than a twig does alone. Fewer bones don't make a
  frame cheaper here, unlike in Unreal: the forest keeps a turn for each part, whatever bone it comes from.
* **Manual Edit edits one plant by hand, its hero** (`Growth.ManualEdit`, `PlantEditing`). A species has many plants, so
  the node holds the one in the workshop when a tool is first taken up, by its age, variant and seed: that age and variant
  grows from that seed in every scene (the leaves on its twigs still come from the species' palette, which goes with the
  scene's seed), and every other plant grows as before. In its inspector, *Move* takes a click on the wood and gives the
  point arrows and rings: all beyond the point goes with it, and what's near it takes a share by a reach and a falloff
  (Unreal's three measures and seven falloffs); *Remove* cuts a branch off, *Trim* cuts it beyond a point (the cut branch
  thinner by the share left, as in Unreal). Option-drag orbits and a drag elsewhere looks round, as ever; the plant shows as
  stems while a tool is up; a handle's drag is one undo step. The file holds the edits by point number
  (`$0.points`, `$0.moves`, `$0.turns`, `$0.removed`), so editing a stage before the node can land them on other branches,
  and the inspector says so when the plant's count of points has changed. A branch's tip has arrows but no rings: there's
  nothing beyond it to turn. `METALRENDERER_PLANT_EDIT_SCRIPT=<folder>` runs all of this in the real window, mouse events and
  all (`PlantManualEditScript`).
* **While a slider is dragged the graph runs stage by stage**, through the same functions the file calls, in the same
  order, with the same random numbers. When it's let go the file compiles behind the workshop, from which point the
  compiled program grows the plant: the same bytes (`PlantSwiftTests`). The line under the graph says how it stands; a
  compile error's *Show* selects its node. A graph with a wire missing says what's missing and the plant stays as it was.
* **Every node shows what it has made** (`PlantStage.swift`, Unreal's vegetation editor has it too): select a node and the
  workshop shows the plant as it stands there, with the same seeds and draws as far as it has come, following a slider as
  it's dragged. A plant still growing (Grower, Grow More, Grafts, Spurs, Carve) is its stems, a colour to a generation; a
  Mesh Builder its wood; Leaves those on their stems; a Foliage Distributor the wood with its twigs hung; on the twig's
  side, the palette's fullest twig so far, standing alone and framed (Skeleton and Light still show the stems of any
  stage). P or the pin on a node keeps the workshop on that stage whatever else is selected, so that a Grower's sliders
  can be dragged watching the wood or the Output. A node's own thumbnail is its stage from the side
  (`PlantThumbnails`: one run of the graph, about 2 ms for the oak, off the main thread, only the latest edit). A node
  with no shape (a Twig Palette, Swift Code on a `LeafSet`, a statement, something upstream not wired) shows a crossed-out
  eye, says why, and the workshop shows the whole plant. `,stage=<node id>` in `METALRENDERER_SCENE` renders one offscreen.
* **Species** are data too (`PlantSpecies.swift`): a `SpeciesDef` holds its colours and textures and where it grows,
  and its recipe (`Growth.Params`, `Growth.Twigs`, leaves on its own stems), which is what the standard chain of stages
  holds (`PlantGraph.standard`, `project`) and what Mutate moves.
* **Curves:** a shoot's two priority ramps (a tip's chance to grow on, a bud's to sprout, by how far up toward the
  target height it is) and a leaf's size along its stem are curves: a line, a taper, or points. Dragging a preset
  turns it into points. Double-click adds a point, Option-click removes one.
* **The stage** is Unreal's tree preview, made here (`Scene+PlantPreview.swift`): its grid floor, a slab 40 m square
  (wider when a lineup needs it) whose edge shows against a grey backdrop (Unreal's M_Grid, computed: metre tiles ruled
  at their edges, crosses every 2 m, filtered over each pixel's footprint; an optional 20 cm subgrid, off, as the
  editor shows none; `Scene.addGridMaterial`, Surface.metal `previewGrid`). The backdrop only camera rays see
  (`Scene.backdrop`, the viewport's clear colour). It is lit as the vegetation editor's Grey Ambient profile: a
  constant, slightly cool grey sky (its studio cubemap's upper half) and a white sun 40° up (4 lux and a sky light of
  2, under its fixed exposure and in the units of the ACES fit here: `Scene.previewUnits`), no air in the distance, a
  mild grade. The levels were checked against a capture of the editor's viewport: the floor, lit and in shade, and
  the backdrop come out within a few levels of it. **Figure** stands a person beside the plant for its
  size (the characters' base body in its T pose, half again the gap of their half-widths away, as Unreal's mannequin;
  boxes without the character library). **Ruler** draws the plant's width (red), depth (green) and height (blue) and
  writes them in metres, in glowing bars only the camera sees. The slider beside them turns the sun and sky about the
  plant, live (*Light rotation*, `RenderSettings.previewLightYaw`), and the button next to it turns them by themselves,
  10° a second (`previewSpin`; the scene's behaviour, `PlantPreviewPlayer`). A first launch, with nothing saved, opens
  the default level (`Scene+DefaultLevel.swift`: Unreal's default level with a row of test spheres), and so does the
  first launch after a new default look (`RenderSettings.currentLook`), which resets a saved copy's look once.
* **The workshop** shows one plant (its age and variant), every age and variant (*Ages and variants*), or the plant and
  six **Mutate** variations of it (*Use 1–6* takes one). The *Skeleton* view shows the stems alone, a colour to a
  generation, and the twigs' stems; the *Light* view colours each stem by the light it got as it grew (dark blue in deep
  shade to yellow in full sun). Drag orbits, scroll zooms, F frames. *Seed* tries other plants of the same species;
  holding *Compare* (or C) shows the saved one. The wind sliders are the Foliage settings'. The line above them is the
  plant's cost: triangles stored and traced, leaves, parts, twigs, and the build time.
* **Edits are live:** the workshop is made again while a slider is dragged (about 20 ms for a tree on an M1 Max: its
  structures are built for speed, uncompacted, with no leaf-fall variants), and the Forest, the valley and the open
  world take the edits when it is let go (*Forest* goes there). An edit is one undo step; a drag is one.
* **Saving:** *Save* writes every changed species to `Assets/Plants/<id>.swift` (`PlantStore.swift`); a file with a
  built-in species' id replaces it, any other is a species of its own. An older `<id>.json` (format 2) still loads until
  it is saved; a `.swift` of the same id beats it (a format 1 file, of the species grown level by level before the growth
  simulation, is not read). A built-in species reset to as it is built in has no file. Unsaved edits are a draft, kept
  between launches until saved or reverted. `METALRENDERER_PLANTS=builtin` ignores the files (benchmarks comparing
  builds), `METALRENDERER_PLANTS=<folder>` reads and saves another folder.
* **New species** (the + menu) start as a copy of the selected one, with seeds and patches of their own. Their
  **Habitat** says where they grow: a tree's weight against the others (base, height on the hills, slope, the stand
  noise, light, or a fixed share), a bush's or ground cover's density and patches. The forest and the open world place
  by these for the built-in species too, with the numbers their formulas had, so their plants stand where they stood.
  New species grow in the Forest and the open world; the valley keeps its own oaks, birches and conifers.
* **Caches:** an edited catalog's fingerprint is in the plants' names (meshes, voxel grids, the open world's tile
  groups), so nothing built for other definitions is reused; the built-in species' names carry `Foliage.version`. A change of
  where plants grow (habitat, variant counts, species) is in the open world's tiles' names too: they are made again.
* `METALRENDERER_SCENE=plants,species=birch,age=young,variant=1,plantseed=7,layout=lineup,view=skeleton|light,figure=1,ruler=1,lightyaw=90,spin=1`;
  `METALRENDERER_BENCH=plants` renders an oak, the oak with its figure and ruler, a birch's lineup, a conifer's skeleton, a bush, ferns, grass and a
  catalog's own species (a weeping birch).
* **Tests:** `PlantGoldenTests` holds hashes of the built-in plants, the forest, the valley and the open world's
  placement (each change of them noted there); `PlantCatalogTests` (curves, JSON, habitats, files, keys),
  `PlantWorkshopTests` (the views, among them the light view; the stage, its figure, ruler and turning lights), `PlantEditorTests` (the parameter tables, Mutate, ages,
  the editor's model); `GrowerTests`, `MesherTests`, `TwigTests` for the growth simulation, its wood and its twigs.

### The building editor

The Building Editor (J or ⌘B, a SwiftUI panel and a Floor Plan window: `Buildings/Editor/`) shapes the styles the city's
buildings are made in, and single buildings' own floor plans; the **Building workshop** scene
(`METALRENDERER_SCENE=buildings`, `Scene+Buildings.swift`) shows what it edits, inside and out, and can be walked in.

* **Buildings have insides.** A building's floor plans are made first (`BuildingPlanner.swift`), then its facades
  from them, then (on demand) its interior (`Building+Interior.swift`):
  * **The plan** is laid out storey by storey around one core: a dog-leg stair (and a lift from a few floors up),
    placed in the topmost tier so it runs from the ground to the top. Partitions stand on the facades' bay lines, so
    none meets a window. *Apartments*: a corridor past the core and flats either side of it (a flat a floor in a
    narrow building), each with rooms on its windows and a hall and bathroom along its door. *A house*: the stair
    against a side wall, a hall beside it, rooms in front and behind, a shop in front if the street has shops.
    *Offices*: open floors round the core and toilets, meeting rooms and offices along the windows, a lobby below.
    *A warehouse*: a hall with racks and pallets, an office and a WC in a back corner. Doors join every room to the
    stair (a breadth-first search adds what is missing); a flat opens onto the corridor by one door only.
  * **The facades follow the plan:** the doors are where the plan's are (the front door, a shop's own), a window
    lights up with its room at night, a bathroom's is small and high, only living rooms and bedrooms have balconies,
    the stair's head on the roof is over the stair. Walls are as thick as they are (0.3 m and more), every opening
    goes through them, and what is behind the glass of a building without its interior (blinds, the dark, room
    boxes, closed doors) is its *fill*, dropped when the interior is there.
  * **The interior:** the walls' inside faces cut round the windows, partitions with doorways and frames, floors and
    ceilings in each room's finish (wood, tile, carpet, concrete, paint), the stair's flights and landings and the
    spine between them, the lift's shaft; furniture by room type (`FurnitureKit.swift`, `BuildingFurnish.swift`:
    beds, sofas, tables and chairs, kitchens, bathrooms, desks, shelves of books, wardrobes, office desk clusters,
    meeting tables, toilets' cubicles, shop counters and racks, warehouse racks and pallets), clutter on them,
    house plants, pictures; ceiling lights, and a switch by each room's door. A tower's identical storeys share one
    mesh (in threes, furnished alike). Nothing is laid flat on anything else.
* **Walking** (V, `Walker.swift`): a person 1.8 m tall who falls, climbs stairs, slides along walls and doesn't pass
  glass, at 120 Hz on the scenes' box colliders. Doors' leaves swing (`InteriorControls.swift`): they open as you
  come up to them and shut a while after, or with E or a click; switches turn a room's lights on and off; lifts
  (`InteriorLifts.swift`) come when called (the button by each landing door) and go to the floor a number key names
  while you stand in them; F is a flashlight. Chairs, office chairs and boxes are rigid bodies (the physics world's,
  on the CPU, asleep at rest): walking into one shoves it, a click and drag carries it, and they tip and fall.
* **Styles are data** (`BuildingStyleDef.swift`): ranges and choices a building draws from, each value from its own
  stream of the building's seed, so changing one range changes that value alone. The five built-in ones are
  `BuiltInBuildings.swift`. The tabs: **Massing** (plan shapes, floors, storey heights, bays, towers' podiums and
  setbacks, roofs), **Facade** (windows, balconies, shops, ledges), **Floors** (walls' thickness, the stair, the lift,
  the corridor, and the shown building's hand edits), **Rooms** (what it is for, and the sizes rooms aim for),
  **Furnish** (clutter, plants, lights, the finishes' colours, glTF props), **Look** (the outside's materials, the
  glow of lit blinds), **Site** (the workshop's lot, night, a city building pinned, the shown building's own style
  and floors, and the districts a style is built in).
* **The Floor Plan window** shows the shown building's plan a floor at a time (its front at the bottom) and edits it:
  *Wall* drags a wall (and every room along it), *Door* adds, turns, moves or (Option) removes a door, *Split* and
  *Merge* rooms, *Type* sets what a room is for; for this floor, the upper floors or every floor. An edit is saved
  with its building (`LotOverride`, `PlanEdits.swift`): it names what it changes by where it is, so it survives a
  change of the style, the floors or the seed while what it changed is still there, and one that finds nothing is
  kept and marked. While walking, a red dot and arrow show where you are.
* **Single buildings:** the workshop's own building (its lot's size and sides, floors, seed), or, with *Pin* in the
  city, the city's building nearest the camera, with its own plan's edits; its own style or floors (Site).
* **The workshop** shows the building, the building between two neighbours of its style, or six **Mutate**
  variations along a street; *Whole*, *Cutaway* (no roof and nothing above a floor) or *Dollhouse* (no front wall
  either); by day or at night. *Seed* tries another building of the style; holding *Compare* shows the saved
  styles. Edits rebuild it live (M1 Max, `BuildingWorkshopTests`, scene and structures: a house 8 ms, six storeys of
  flats 40 ms, a twelve-storey office tower 57 ms); the city and the open world take them when a slider is let go.
* **Interiors on demand.** A city of 868 buildings can't hold all their interiors: the building you come near
  (within `interiorReach`, 30 m, and not while flying past) gets its interior, made in the background and swapped
  in like the open world's next tile (its other buildings keep their structures: their meshes are named), and
  loses it when you leave. In the open world the building's tile is made without it and the scene adds it with its
  interior, still (the world's scenes are: doors stand open, the lifts wait at the ground floor, the furniture
  doesn't move, the lights come on at dusk), and the terrain is the walker's ground everywhere.
* **Saving:** *Save* writes every changed style to `Assets/Buildings/Styles/<id>.json` and single buildings'
  plans to `Assets/Buildings/overrides.json` (`BuildingStore.swift`); a file with a built-in style's id replaces it,
  any other is a style of its own (built now and then in the districts it names). Files are read over a plain
  style's defaults, so a field added later keeps its default. Unsaved edits are a draft until saved or reverted.
  `METALRENDERER_BUILDINGS=builtin` ignores the files, `=<folder>` reads and saves another folder.
* **glTF props:** `Assets/Props/props.json` (`PropLibrary.swift`) lists models to stand in for generated pieces:
  `{"props": [{"file": "Props/armchair.glb", "replaces": "armchair", "rooms": ["living"], "chance": 0.5}]}`. Each is
  fitted into the piece's box wherever the furnishing put it (scaled evenly, its front, +z, into the room).
  `METALRENDERER_PROPS=none` leaves them out.
* **Light by day:** rooms without windows of their own (halls, corridors, stairs, wet rooms) and an office's work
  rooms keep their ceiling lights on by day too (`RoomType.litByDay`); other rooms only at night. Inside, GI's hits
  see the sun through rays (see "Light-visibility maps"), so a room is lit by its sun patch and its windows, with
  dark corners, not evenly. The city has auto exposure, so a room lit by its windows isn't black at the street's.
* **Ceiling lights:** a room's panels are one rect light per 8 m piece, drawn as its panels; each lights only its
  storey under it (`Scene.Light.reach`), so the street and the other storeys spend no shadow rays on it.
* **Costs** (M1 Max, release, whole frames, 640×400 upscaled 3×, cascades GI, `METALRENDERER_BENCH=buildings`): a
  building from outside 10–17 ms a frame by day, a room 14 ms (an open office 19 ms, 189 lights); at night, with
  every room's lights there to switch, 21–25 ms, ReSTIR DI most of it. An off
  light still costs its sampling; a scene's doors and lifts cost a refit of the top level only on the frames they
  move.
* `METALRENDERER_SCENE=buildings,bstyle=office,width=34,depth=30,sides=free,floors=12,bview=cutaway,cut=3,night=1`;
  the city's `interiors=0` turns interiors off, `reach=` sets how near. `METALRENDERER_BENCH=buildings` renders each
  style, the cutaway and the dollhouse, rooms by day and at night, an office floor and a city's and the open world's
  building from inside.
* **Tests:** `BuildingPlanTests` (rooms tile every storey, nothing overlaps, everything is reached from the stair,
  the stair is the same on every storey; interiors' meshes are sound), `BuildingEditorTests` (styles round-trip and
  fit their sliders, districts, undo, pushes, copy and paste, Mutate, saving, hand edits change the plan and survive
  regeneration, glTF props), `BuildingWorkshopTests` (what the workshop holds, its loose furniture, reload times),
  `WalkerTests` (in through the door, up every flight, walls and glass hold, jump and crouch, doors and lifts),
  `CityTests` (a city with one interior keeps the other buildings' meshes), `WorldTests` (a tile without the building
  that has its interior).
* **Limits:** the open world's interiors are still (no switches, lifts or loose furniture there: the world's
  instance groups need a still scene); interiors on demand are one building at a time;
  hand-edited plans keep rooms rectangular.

### The character editor

The Character Editor (H or ⌘Y, a SwiftUI panel: `Characters/Editor/`) makes people. The **Character workshop** scene
(`METALRENDERER_SCENE=people`, `Scene+Characters.swift`) shows what it edits; entering the workshop opens the editor.

* **A character is data** (`CharacterDNA.swift`): a seed, six macro sliders (male … female, age, thin … heavy, slight …
  muscular, height, stocky … long-limbed), morph offsets by name, bone-group lengths and the skin's look. The editor and
  (later) the NPC generator only write DNA; `CharacterBuilder` makes the mesh, skeleton and materials from it. Six
  built-in people (`BuiltInCharacters`, in `CharacterStore.swift`) show what the sliders reach.
* **One base body for everyone** (`CharacterBase.swift`), made once from the library's Y Bot and kept in a cache file
  next to the character library's (about 7 s to make on an M1 Max, 3 ms to read):
  * The Y Bot's skin as a distance field (`BodySurface`, flooded from outside so its joint pieces don't count,
    smoothed so the grooves between its panels close), its hollow elbows filled by its bones' shapes.
  * Its trunk mostly an **anatomical loft** (`TrunkLoft`): rounded cross-sections from the crotch to the neck, a man's
    average widths and depths, meeting the Y Bot's limbs, neck and head over a few centimetres. The mannequin's narrow
    waist, deep pelvis and panel edges go.
  * **Hands made again** from the finger joints: a palm and five fingers of round cones, on the forearm's end (the Y Bot
    has mittens).
  * Meshed by **sparse surface nets** (`SurfaceNets.sparseMesh`, 2.5 mm, only the bricks near the skin), simplified
    (`MeshSimplifier`), smoothed without shrinking (Taubin). One closed surface, about 106k triangles with the head.
  * **A sculpted head** (`FaceSculpt.swift`) in place of the mannequin's egg: a distance field of smooth primitives at a
    man's average proportions (skull, face, jaw, neck), with a brow ridge, cheekbones, eye sockets with lids round the
    eyeballs and their openings cut, a nose with nostrils, lips with the mouth cut into a mouth, and ears (rim, ridge,
    bowl, lobe). It is meshed at 1 mm apart from the body and sewn to it across the neck; the simplifier keeps the
    vertices where the surface bends sharply (ears, lids, nostrils, the lips' parting) and where colours meet.
  * **The face's own parts** (`FaceParts.swift`): eyeballs with the cornea's dome and iris and pupil rings, both rows of
    teeth, a tongue; each triangle of the character takes one of its materials (skin, lips, brows, sclera, iris,
    pupil, teeth, mouth, the thin skin of the ears and nostrils, and a crowd's hair cap).
  * **UVs for the skin** (`SkinAtlas`, in `CharacterSkin.swift`): the head and neck unrolled round the head's upright
    axis, the angle from the front (both sides share the texels: the map folds at the face's middle and the back of the
    head, so no vertex is split) by the height; the body is on the textures' plain last row.
  * **Skinned to the Y Bot's skeleton**, so every clip of the library plays on it: each vertex takes the weights of the
    Y Bot's skin under it (facing the same way, within 3 cm), the hands' from their bones, the rest from their
    neighbours; then smoothed twelve times (the Y Bot's panels each ride one bone, and a neck there tears).
* **Morphs** (`CharacterMorphs.swift`) are sparse deltas on the base, generated rather than sculpted: smooth bumps on the
  body's own coordinates (which bone, how far along it, at what angle round it) for fat (where men and women carry it),
  muscle, thinness, age, and ten shape sliders (chest, belly, waist, hips, seat, shoulders, neck, arms, thighs, calves).
  A woman is the female loft (wider hips, a narrower waist, ribcage and shoulders, breasts) less the male one, plus the
  X Bot's skeleton.
* **Face sliders** (`CharacterFaceMorphs.swift`, the editor's **Face** tab): eyes (spacing, height, opening, tilt,
  deep-set), brows, nose (length, width, bridge, tip), mouth (width, fullness, height), jaw and cheeks, ears; each
  section has its own dice. Every slider moves both sides alike; the eyeballs and teeth move whole. The macros shape the
  face too: a woman's (a smaller brow ridge, jaw and nose, fuller lips), an old one (longer nose, larger ears, thinner
  lips, sagging cheeks), a heavy one and a thin one.
* **Faces move** (`CharacterFace.swift`), on the GPU in the skinning kernel, per pose slot: expressions are morph
  targets with their normals' change (the jaw opening, smile, frown, brows up and down, and mouth shapes for speech),
  and the lids and eyes turn about the eyes' centres (the Mixamo rig has no eye or jaw bones), so a blink folds the lid
  over the eyeball and the eyes can look at the camera. Every face blinks (seeded, every few seconds); the workshop's
  can smile, frown, look surprised, talk, or go through them all (*Face* in the Face tab, `expr=` in
  `METALRENDERER_SCENE`), their eyes on the camera (`gaze=`). The GPU's faces match the CPU's within 2 µm
  (`METALRENDERER_CROWD_CHECK=1`).
* **Skin** (the editor's **Skin & Hair** tab):
  * **Light under the skin** (`skinUnshadowed`, `Shaders/Hair.metal`): a material with `params.w < 0` is skin. Its
    diffuse light wraps past where the surface turns from the light, red furthest (blood takes the green and blue
    first), which softens and reddens the shadow's edge; the ears and the nostrils' wings glow red with light from
    behind (their shadow rays start past them, so thick parts stay dark). It is in the light term, so the denoisers,
    Sampled lights and the composite shade it alike; the reference path tracer shades it the same.
  * **Textures drawn from the face** (`SkinTextures`, `SkinChart`): each texel of the atlas knows the point of the head
    it shows, so features are placed by the sculpt's landmarks: pores (wider on the nose and cheeks), lines across the
    lips, wrinkles with age (forehead, between the brows, crow's feet, under the eyes, beside the mouth, the neck), a
    mottle, redder cheeks, nose and ears, darker hollows under the eyes, a lash line, a man's beard shadow, freckles,
    age spots, moles and makeup (blush, eye shadow, lipstick); an oilier forehead and nose. Colour and normals are 1024²,
    drawn in tens of milliseconds and kept by the generated-texture cache (quantised: a drag remakes them a few times).
* **Hair** (`CharacterHair.swift`): nine styles (bald, buzz cut, receding, short, side parting, slicked back, curly,
  bob, long) with length and curl sliders, five beards (stubble, short, full, goatee, moustache), brows (a density
  slider) and lashes, coloured from the DNA (eumelanin, pheomelanin, grey; age greys it):
  * **Strands** in the workshop: groomed once on the base's head (guides along the style's flow, falling with length,
    kept off the head, neck and shoulders, cut where the style says; each drawn strand follows its nearest guide,
    clumped, curled and strayed), drawn as curves with the hair BSDF. Each strand's root is a point of one of the base's
    triangles, so every frame `crowdHairKernel` carries it after the skinning: scalp hair turns with the head's bone,
    brows, lashes and beards with their triangles, so the brows rise, the lashes blink and the beard opens with the
    jaw. About 30,000 strands for one character (a third as many each in a lineup); the GPU matches the CPU within
    1 µm (`METALRENDERER_CROWD_CHECK=1`).
  * **Caps** in crowds (`CharacterHairCap.swift`): one closed shell round what the style's strands fill (a sample of
    them as tubes, joined to a shell over the scalp, meshed and simplified for each level of detail), part of the
    character's mesh on the head's bone, kept in a cache file per style. *Hair* in the tab (`hairs=strands|caps|none`)
    shows the workshop's characters with either.
* **The macro rig** (`MacroRig`, in `CharacterBuilder.swift`) turns the macros into morph weights and bone scales: sex
  blends toward the female shape and the X Bot's skeleton (and 7% shorter), weight into the male or female fat, age into
  sag, less muscle and (past 60) a little height. Bone scales lengthen bones along their axis (the skin across them
  less), or scale a head, hands or feet whole; the skin is carried by the joints it hangs on, and the clips' root travel
  scales with the hips' height.
* **The workshop** shows the character, everyone (*Everyone*), or it and five **Mutate** variations (*Use 1–5* takes
  one), in a T pose, an A pose, idling, walking or any clip of the library, whole or its face close. Each slider has a
  **lock**: the dice on a group (or *Randomize all*) draw the unlocked sliders again, from near the middle of their
  ranges; Mutate leaves locked ones alone. Holding *Compare* (or C) shows the saved character.
* **Edits are live:** the workshop is made again at each edit (M1 Max, `CharacterHairTests`): 11 ms for one character
  without hair (morphs and skeleton 5 ms on the CPU, its structures 6 ms), 12.5 ms with a cap, 35 ms with strands (their
  curves' structures 17 ms), 128 ms for all six with strands. A style's strands take 50–580 ms to groom the first time
  and are kept; a cap 0.3–2 s, kept in a cache file. The kit (base, morphs, face rig) takes about 10 s to make, 15 ms
  to read from its cache. An edit is one undo step; a drag is one.
* **Saving:** *Save* writes changed characters to `Assets/CharacterDefs/<id>.json` (`CharacterStore`); a file with a
  built-in's id replaces it. Unsaved edits are a draft, kept between launches. `METALRENDERER_CHARACTERS=builtin` ignores
  the files, `=<folder>` reads and saves another folder.
* **Crowds of them:** `METALRENDERER_SCENE=crowd,cast=generated` fills the crowd scene with the catalog's people
  instead of the mannequins (`METALRENDERER_BENCH=charactercrowd`: 2048 of them on 64 poses, 18.3 ms a frame on an M1
  Max, blinking, with skin and hair caps: 0.75 ms more than without; diffuse materials there, as glossy eyes would turn
  on the reflection pass for the whole frame). Scenes without skin compile without it (SKIN, a shader feature bit).
* `METALRENDERER_SCENE=people,person=woman,pose=walk,cview=face,clayout=lineup,hairs=caps`; `METALRENDERER_BENCH=characters`
  renders each built-in character, faces from the front, side and three quarters (at full resolution), each
  expression, an ear, everyone (with strands and with caps), hair styles and beards the built-ins don't have, poses
  and clips, and close-ups of hands, waist and shoulders.
* **Tests:** `CharacterDNATests` (JSON, defaults, sanitizing, the catalog and store), `CharacterBaseTests` (a closed
  skin, weights, stretch over every clip, symmetric morphs, height by its slider, repeatable builds, the cache, the
  workshop and its remake time), `CharacterFaceTests` (the face's parts, a blink closing the lids without touching the
  eye, the gaze, the jaw parting the lips, expressions and face sliders touching only the face, blinks),
  `CharacterSkinTests` (the UVs, the chart covering the head, the textures plain below the neck and following the
  landmarks and the DNA, wrinkles with age), `CharacterHairTests` (every style rooted on the scalp and off the head, the
  long styles cut, the beard, brows and lashes where they belong and the lashes blinking, caps by style and on every
  level, the workshop's remake time with hair), `CharacterEditorTests` (the parameter table, Randomize, Mutate, undo,
  saving).
* **Next** (one pull request each): clothes and cloth; NPC archetypes, crowds in the city and generated bodies in the
  physics scenes. Hair doesn't swing yet (it rides the head and the face).

### Generated plants

The plants are made at load time from a seed (`Foliage*.swift`) and their species' definitions (the built-in ones, or
`Assets/Plants`: see "The plant editor" above). The design follows Unreal Engine's Mega Plants (the Procedural Vegetation Editor, Nanite Assemblies, skinning and voxels), adapted to a renderer that only traces rays.

**The generator** follows Unreal's Mega Plants (PVE) the way it grows plants, in original code (`Plants/Growth/`):
* **Growth simulation** (`Grower.swift`): a plant grows bud by bud over a number of cycles. Each cycle every live tip
  may grow an internode (its *apical ramp*, by how far up toward the target height it is), leaving a dormant bud
  behind it, set round the axis by its phyllotaxis (spiral, alternate, whorls); a dormant bud may sprout a branch (its
  bearing axis's *axillary ramp*), unless a growing tip above holds it back (apical dominance: auxin that falls off
  down the axis), it lacks light, or the plant has its generations. Internodes turn toward the light (phototropism)
  and the sky or the ground (gravitropism); branches flatten toward the horizontal. Wood thickens below new growth
  each cycle (a pipe model), ages (ethylene: twigs only on young wood) and sags under its load as a beam, a little each
  cycle. Branches that stay in deep shade are shed (senescence); ripe tips may fork. A younger plant is the same seed
  grown fewer cycles toward a lower height.
  As Unreal's grower, a shoot may ask more light of its buds than another (`Shoot.requirement`: the oak's trunk nearly
  open sky, its branches none), turn its new branches toward the light as they leave (`sproutLight`), keep the first
  nodes of every axis bare (`Params.bareNodes`, Unreal's radical auxin); short spurs may grow at the last generations'
  nodes once the plant is grown (`Params.spurs`, what Unreal's sample tree gets from growing on), small shoots be grafted
  onto the outer branches (`Params.grafts`, Unreal's graft distributor: large and along the branch inside, small and
  square to it at the tips; their wood is new, so they carry twigs deep in the crown), and the trunk's foot be carved
  off with the plant lowered onto the cut (`Params.carve`). The oak takes its values from Unreal's Mega Plants sample
  tree (DeciduousTree_01's graph): a leader to the top, a clear bole of about 2 m, a branch at nearly every node above
  it climbing toward the sky, a rounded crown 12 m tall and about 9 wide, of about 1,200 twigs.
* **Light** (`LightField.swift`): instead of Unreal's rays from every bud, a voxel grid of the shadow the plant casts
  on itself: each point of wood and young leaf darkens a cone of cells below it, and a bud's light is its cell's, its
  way to the light the least shadowed side.
* **Mesher** (`Mesher.swift`): each branch a tube along a twist-free frame, thinner by generation, its axis wandering
  in smooth noise; the trunk's foot flared and lobed into buttresses that fade with height; more sides on thick wood;
  UVs round the tube in turns of its girth (square texels), with the generation in U's whole part for the shading
  (bark paler on young wood, moss on the trunk's upper side).
* **Twigs** (the graft palette): each species grows six small twigs with the same simulation, sparse to dense, their
  leaves a scanned leaf sheet's leaves traced into outlines (`LeafOutline.swift`: the texture fits the shape, no
  alpha test). The oak's are elliptic and smooth-edged, 15 cm, as the Mega Plants tree's in Unreal's vegetation editor
  (`leaves-oak`, ambientCG's LeafSet022); the birch has pointed, serrated ones (`leaves-birch`, LeafSet014) and the
  bush round, toothed ones, a hazel's (`leaves-bush`, LeafSet009), all 3 by 2 (`info.json`'s `"cells"`;
  `LeafRecipe.sheet` names a species' sheet; LeafSet024's beech leaves, `Assets/Textures/leaves`, 3 by 3, are the
  default). A sheet's albedo is made ready for its species' tint (`TextureSet.sheetAlbedo`): the card around the
  leaves filled with leaf colour, so edges and far mips don't read grey, and each pixel's hue drawn most of the way
  to the leaves' mean, so a lime sheet tinted olive keeps its pale midrib and spots instead of turning them pink. The
  leaves are glossy (roughness 0.35 to 1 from the scan, about 0.6: the sun's highlight), but the camera's leaves trace
  no reflection rays (Reflections.metal: the diffuse GI stands in; a forest's crowns cost 1.4 ms of them). One leaf in
  seven turns olive-brown and undersides are greyer (Surface.metal `LEAF_BROWN_SHARE`); a twig's wood carries its
  generation past `Growth.twigWood` in U and shades as young yellow-green stems (`TWIG_WOOD_TINT`).
  Twigs hang as Unreal's foliage distributor hangs them in its hormone mode: every `spacing` back from each tip while
  the wood is young (ethylene). The oak's (as the sample tree's Leaf_Twig meshes, a short shoot crowded with about a
  dozen leaves set round it: a clump) hang every 0.3 m on every branch and the trunk's top, left and right of the branch
  in turn in a plane of the branch's own, rolled from the level by up to 60° (`Twigs.alternate`, `roll`), 83° from
  it, 1.7 to 2.3 times their size and larger toward the branch's foot (`alongScale`): big leaves, 20 to 30 cm, on thin
  twigs. Its shaded twigs are nearly as leafy as its lit ones (`sparse`: Unreal's palette picks at random).
  Each leaf is a domed blade, 4 triangles a row with a midrib (6 rows, 24 triangles): its edges and its tip droop by the recipe's `fold`, with the
  curved surface's normals, so up close it shades round rather than as flat facets (convex toward the sky: a cup would
  shadow itself in hard triangles). The crown's normals that a tree's leaves shade with far off fade out under a
  pixel of 3 mm (Surface.metal's `LEAF_CROWN_NEAR`), where a leaf is tens of pixels long and shows its own shape. The distributor hangs a few hundred to about a thousand on each tree's young wood, from the tips back,
  turned toward the light; denser twigs in the light, sparser ones in the shade, which the shading also tints.
* **Leaf distributor:** leaves along stems by phyllotaxis, in a shuffled order, so any leading part of them is a
  random sample (leaf fall drops the rest).
* The same seed gives the same plants, built in parallel or on one thread (`FoliageTests`).
* **Measured against Unreal's sample trees:** the vegetation editor's plugin ships grown skeletons of a beech, a
  quaking aspen, a hazel and a Norway maple (`SampleAssets/Tree_*/Instances/*.json`: points with radii, branches with
  their generation and twigs). The birch and the bush were tuned to their counterparts' measures, nothing of them
  copied:

  | | height | width / height | trunk radius | branches, generation 2 / 3 / 4 | twigs |
  |---|---|---|---|---|---|
  | Unreal's aspen | 13.9 m | 0.29 | 0.115 m | 26 / 81 / 57 | 634 |
  | the birch, before | 14.9–15.9 m | 0.20–0.37 | 0.208 m | 17–19 / 16–37 / 0–14 | 112–228 |
  | the birch | 13.2–13.9 m | 0.27–0.33 | 0.120 m | 16–19 / 64–69 / 41–80 | 407–561 |
  | Unreal's hazels | 1.7–2.9 m | 0.58–0.74 | 0.012–0.018 m | | 82–215 |
  | the bush, before | 1.9 m | 0.81–0.86 | 0.052 m | | 94–113 |
  | the bush | 1.9 m | 0.81–0.86 | 0.016 m | | 94–113 |

  The birch's buds sprout however shaded (its `light.requirement` 0: any requirement at all left its inner crown
  bare), its trunk's internodes 0.4 m and its wood a little over half as thick; the bush's stems are a third as thick.
  The oak was matched to the vegetation editor's own picture before (see "The plant editor"); the conifer, the dead
  tree and the fern have no sample to measure. Unreal's sample trees each have a leaf of their own too (their twigs
  are Quixel meshes, not installed here); so do the birch and the bush now (see "Twigs" above). A species' plants are
  named by its recipe's hash, the built-in ones' too, so a retuned species makes new cache files (its far voxels).

The whole library (7 species, 29 plants, 30 twigs) takes about 21 ms on one thread of an M4 Max
(`METALRENDERER_FOLIAGE_TEST=1`).

**The Forest** is 320 m of rolling ground (a heightfield, 205k triangles) with a level clearing around the camera and a trail leading out. Trees stand on a jittered grid, thinned by slope and a noise; conifers take the hills, oaks the low ground, birches the clearing's edge and the trail. Bushes and ferns grow under them, and grass in 2 m patches of 800 blades around the clearing. The valley's trees are the same plants.

**In Metal's structures** (`PlantTracing.swift`, `Shaders/Foliage.metal`):

| Megaplants feature | Here |
|---|---|
| Nanite Assemblies | A third instancing level, by Metal's multi-level instancing (`max_levels<3>`). An assembly's parts are the instances of an instance structure of its own, a *variant*, and a plant's top-level instance names one; a part is a placed mesh. The forest stores 283k triangles instead of 2.25M. An assembly has a variant per phase of the wind (8, `PLANT_PHASES`) and, if it drops its leaves, per share of them still on it (5: none, a quarter, half, three quarters, all), so 40 for a deciduous assembly and 8 for an evergreen. A plant names the variant of its phase's bucket and of its quantised share. |
| Skinning and wind | Every part has two rigid bones (its limb, and itself on that limb), and the plant leans about its foot. With wind, every frame `plantWindKernel` poses the variants' parts (the bones at the variant's phase and the mean gust) and Metal refits the variants plants name: under Metal 4 side by side in the frame's encoder, under Metal 3 two to an encoder (three or more instance refits in one encoder crash the M1 Max's driver). Only the plants within the sway reach (`swayReach`, "Sway reach", 20 m by default) name posed variants; farther ones name their assembly's variant at rest, built once and never refitted, and still lean as a whole. With time paused (and nothing else changed) nothing is posed, written or refitted. Plants of the same bucket swing their boughs together; the whole plant's lean is each plant's own, in its instance's transform (`Wind.plant` mirrors the shader's `plantWind`). The shading turns the hit point at this frame's time and the last one's, so moving leaves have motion vectors. Grass and ferns have no bones: a patch's instance is sheared downwind by its height (`Wind.cover`). |
| Nanite Voxels | Each plant has a 32-voxel grid with two coarser levels (1.7 MB for the forest). A voxel holds its optical depth, its share of leaf and its mean normal. With "Far plants as voxels" (off by default, below), a plant whose voxels are about 2 traced pixels (the `lod` setting) names its grid's box at that level instead of its variant, and the ray queries march it; a ray stops in a voxel with the probability that it would have hit something there. Every ray sees a plant the same way, since the level goes by the camera. |
| Seasons | The Season setting recolours the leaf materials, each shade of each species in its own time, and from late autumn drops leaves: in a variant for fewer leaves, a leafy part's structure is over a prefix of its mesh's triangles (the leaves are shuffled, and fall from the end). Conifers keep theirs. |
| Two-sided foliage | A share of the leaves (35% for broad leaves) shows the light of its far side: for those, lighting, shadow rays and bounces use the flipped normal. Which leaves is fixed per leaf. It is an approximation: a leaf is lit from one side or the other, never both. The path-traced reference does the same, so the GI methods agree with it (below) without that proving it right. |

**Textures** are generated too (`FoliageTextures.swift`): furrowed bark, birch bark, a veined leaf, a needle, a grass blade, and a colour map of the forest's ground (moss, the clearing, the trail, rock on slopes). A plant's texture is detail on its material's colour and has a fixed mean, so a plant's far voxels, which use the colour alone, match its triangles (within 1% from above).

**Leaves as cards** (`cards=1`, off by default): each stretch of twig becomes two crossed rectangles showing a picture of the twig with its leaves, cut out by an alpha mask. The mask's texel coordinates ride in the spare floats of the card's triangles. Card meshes are non-opaque, and the ray queries' loop tests their candidate triangles against the mask (`rtCutout`). In software ray tracing that is slow (below).

| Foliage setting | Default | Effect |
|---|---|---|
| Wind | 0.4 where there are plants | 0 = still, 1 = strong. At 0 the wind code is compiled out of the kernels. |
| Wind direction, Gusts | 25°, 0.7 | Where it blows to; how much it comes in waves, which travel downwind. |
| Season | 0.3 | 0 = spring, 0.3 = summer, 0.5–0.8 the leaves turn and fall, 1 = winter. |
| Leaf translucency | 1 | Scales every species' share of backlit leaves; 0 = opaque leaves. |
| Distance LOD (voxels) | 2 px | The voxel size, in traced pixels, at which a plant is marched instead of traced. 0 = never. At 4, near trees turn visibly grainy. |
| Far plants as voxels | Off | Far plants as their voxels instead of their triangles: the assemblies in a scene that moves, picked every frame, and baked plants in a still one. Slower wherever it was measured (below). `voxels=1`. |
| Trees, Undergrowth, Plant seed | 2500, 100%, 1 | The Forest. Applied when the slider is released. |
| Leaves as cards, Plants as plain meshes | Off | See above. |

**Voxels** (`VoxelLOD.swift`, `VoxelGrids.swift`, `PlantTracing.swift`). Baked plants have the assemblies' grids (the same cells: one builder, `FoliageVoxels.Plant`). Each grid level is a bounding-box structure of one box, whose primitive data names the grid and the level. A far assembly's instance names its grid's box at its level, picked every frame; a far baked plant's wood instance points at its level's box and its leaf instance is masked out. The ray queries become intersection queries: the traversal hands each box it meets to the shader, which marches it (`rtVoxels`) and keeps the nearest hit itself, while triangles stay the traversal's own. The levels go by the camera, Freeze LOD and the `lod` bias included.
* A still scene's instance structure is built once, for tracing. When the camera has moved a metre, the levels are picked again on the CPU (the open world's 700,000 plant instances in 14 ms) and another structure is built in the background (36 ms on an M1 Max) and swapped in at a frame's start: the levels trail the camera by a few frames, and the frames trace as fast as before. Benchmarks rebuild at the frame's start and wait, so their pictures don't depend on timing.
* Measured on an M1 Max (software ray tracing), the forest from above, 960×600: the voxels have the triangles' mean brightness (73.8, 77.2, 67.6 against 73.8, 76.7, 67.9) and the LOD view matched the custom tracer's (since removed) plant for plant. But the intersection queries cost every ray about 30% (`forest`, every view, no plant as voxels), more than far plants as voxels save (9% of the frame from the air, nothing from the ground).
* Measured on an M4 Max (hardware ray tracing, Metal 4; `METALRENDERER_BENCH=forest` and three views of `worldroads`, medians of 3 alternating rounds): the intersection queries alone cost a frame 3–15%. With far plants as voxels the forest takes 4.7–9.6 ms a frame against 2.6–4.9 ms with triangles, and the open world's views 8.7–11.5 ms against 2.7–3.8 ms. The cost is the hand-over: every box a ray meets stops the hardware's traversal and gives the ray back to the shader. Handing the road views' boxes over without marching any takes 8.4–9.4 ms a frame; marching them all adds 1–2 ms. The hardware gets through a far tree's triangles faster than it gets to the shader and back.
* So far plants are triangles by default, on every Mac. With voxels on by default wherever there is ray-tracing hardware, the open world took 14–72 ms a frame here (`METALRENDERER_BENCH=world`) instead of 2.9–5.1 ms.
* But in the wind the forest's frame is a little faster with voxels (M4 Max, "forest moving", 960×600: 16.5 ms against 17.2): a far plant as a box has no variant to refit, and the wind's pass takes 8.5 ms instead of 11.7, more than the boxes cost the trace (3.05 against 2.10 ms) and the cascades' rays (2.03 against 1.25).
* **Not kept: GI rays' level of detail** (`raylod`: a GI ray marches a far plant's grid no finer than its cone needs where it meets it, as the custom tracer did, where it made the open world's frames 7–10% faster). On Metal's tracer it can only coarsen the plants that are boxes already, and what a box costs is the hand-over, not the march: in the moving forest with voxels the cascades' rays took 2.03 against 2.01 ms (the picture within RMS 0.4), and from the air, every far plant a box (`forestcheck`, "baked voxels aerial", 3 alternating rounds), 3.13 against 3.19 ms and the frame 11.34 against 11.54. Giving the plants that are triangles to the camera a box for the GI rays alone would put the hand-over on every GI ray that meets a plant, which the numbers above say costs more than the triangles.
* **Not built: the camera's level picked in the shader** (the custom tracer's `cameraVoxelLevel`, which spared its prep pass writing a level into every plant's record). Here the CPU picks the levels and a changed pick builds the top-level structure instead of refitting it; with the shader picking among the voxel levels, only a plant's change between triangles and voxels would. The whole top-level structure's pass is 0.10 ms of the moving forest's frame, with voxels or without: there is nothing to save.

**Cost** on an M1 Max with Metal's tracer (software ray tracing), the default shot (cascades, 3× from 640×400, wind 0.4; whole frames, `METALRENDERER_BENCH_SPLIT=0`): 53.3 ms in the wind, 42.2 ms without it, against 46.0 ms on the custom tracer before it was removed and 27.2 ms for the plants baked and still. The wind's pass, posing the variants and refitting the 232 the plants name, is about 11.6 ms of the GPU's frame. The M4 Max has not been measured since.

Since then (M1 Max, `METALRENDERER_BENCH=forest`, 960×600 and 3× from 640×400, whole frames, fastest of 2 alternating rounds against the build before):

| Setting | Before | Now | What did it |
|---|---|---|---|
| forest static (paused, wind 0.4) | 83.0 ms | 74.7 ms | nothing posed, written or refitted while time stands still |
| forest closeup (paused) | 91.6 ms | 84.3 ms | the same |
| forest 10k trees (paused) | 131.3 ms | 125.3 ms | the same |
| forest moving | 83.1 ms | 77.7 ms | the sway reach (40 m), two refits to an encoder |
| forest moving 3x | 52.9 ms | 45.9 ms | the same |

* The wind's pass is 6.2 ms with a 40 m reach, 1.7 ms with 20 m (moving 3x: 41.7 ms a frame) and 0.6 ms with 10 m; posing every variant's parts is 0.08 ms of it, the rest is the refits. Two refits to an encoder alone are 3% of the moving frame.
* The default reach is now 20 m: the moving forest takes 77.3 ms a frame against 79.5 ms at 40 m, and 44.3 against 47.5 ms at 3x (fastest of 2 alternating rounds).
* With the reach, a plant's boughs stand at rest beyond it: from the air every crown does, and only whole trees lean. The pictures differ from before where those boughs were posed.
* The plants' structures that never change (the leafy meshes' prefixes, the variants at rest, a still scene's one set of variants) are compacted.

Before, on an M4 Max, the forest moving, 640×400 upscaled to 1920×1200 (`METALRENDERER_BENCH=forest`, "forest moving 3x"), whole frame and the trace pass; every row but the last on the custom tracer:

| | Frame | Trace |
|---|---|---|
| Custom tracer, wind 0.4 (the default) | 12.8 ms | 6.6 ms |
| Wind off | 11.1 ms | 5.4 ms |
| Autumn (season 0.8) | 14.4 ms | 7.5 ms |
| Voxels off (`lod=0`) | 13.1 ms | 6.7 ms |
| Leaves as cards | 14.6 ms | 7.6 ms |
| Plants as plain meshes (`baked=1`), still | 10.0 ms | 4.5 ms |
| Metal's tracer (hardware ray tracing), plain meshes, still | 3.1 ms | 0.7 ms |

* On that Mac, Metal's hardware ray tracing was three times as fast on the baked forest as the custom tracer. How it does with the assemblies, their wind and leaf fall there is still to be measured.
* The valley costs 2.5 ms a frame with its 16 generated trees, up from 1.9 ms with the box-and-sphere placeholders (2.4 ms with the wind off).

**Checks** (`METALRENDERER_BENCH=forestcheck`; the four below were run on the custom tracer):
* The forest as assemblies and as baked meshes, with opaque leaves, from the clearing and from above: the same mean brightness (79.4 against 79.3, 72.8 against 72.8 of 255), and single pixels differing on thin geometry (1–3% of them by more than 8 levels).
* Leaves against the sun, each GI method against a 512-frame path-traced reference: means within 1% (71.3 for the reference; 70.9 path traced, 71.2 cascades, 70.6 ReSTIR GI).
* The LOD level view from above: triangles blue, the three voxel levels green, orange and red.
* Scenes without plants render bit-identical to before the plants were added (Cornell, stress, market, gallery).
* On Metal's tracer (M1 Max, 960×600) the mode's assemblies take 69.8 ms a frame (65.6 on the custom tracer) and its leaf cards 223 ms (83): every card triangle a ray meets is handed back to the shader for its alpha test. Its `baked voxels aerial` and `baked lod view` settings show far baked plants as voxels.

**Loading** (from the launch to the scene ready to draw; `swift build` is the unoptimised build Xcode's Run uses):

| | Unoptimised, before | Unoptimised | Optimised |
|---|---|---|---|
| Forest, custom tracer (since removed) | 9.9 s | 0.9 s | 0.17 s |
| Forest, Metal's tracer | 4.7 s | 1.25 s | 0.2 s |

* An optimised build never needed help: the whole forest is made in 0.1 s. An unoptimised one runs the same loops 30 to 100 times slower, and three things took nearly all of its time.
* **The plants' voxels are cached** (`SectionFile.swift`, `GeneratedCache`), and so were the custom tracer's trees of the meshes: 6.5 s to build both, 0.35 s to read. A file is named by a hash of the geometry it was built from (SHA-256, which the hardware does: tens of megabytes in milliseconds in any build), so changed geometry is another file and none is ever stale. (The trees were cached in unoptimised builds only: see below.)
* **A generated texture is named by what it is drawn from** (its generator's version and the seed), not by its pixels, and is drawn only when the texture cache doesn't have its mip chain: the forest's ground map took 1.7 s. `FoliageTextures.version` is the name's version; a test holds each texture's hash and fails when a pattern changes without it.
* **What takes a loop over a plant's vertices is done for all plants at once**, on every core (`Scene.Flora`): the parts' boxes of an assembly (1.1 s) and the baking into plain meshes (2.6 s).
* The cache's files are arrays of the structures the renderer uses, each at a page boundary behind a table of sections: nothing is parsed, and a file of another format, for another key or cut short is a miss. Reading one copies its arrays; it saves no memory.

**What didn't help:**
* **Caching the custom tracer's trees in an optimised build.** It built a city's trees (5.3 million triangles) in 0.13 s, and takes 0.15 s to hash the meshes and copy the trees out of their 420 MB file. The forest gains 55 ms, the city nothing: not worth the disk.
* **A file of the plant library** (meshes, parts, bones). Planned, and not needed: the library takes 17 ms unoptimised; what was slow was done per plant on one core.
* **Leaf cards.** They store fewer triangles (the forest's 24 boughs lose 9,900 of theirs) and were 13% slower on the custom tracer (14.6 against 12.9 ms); on Metal's, in software, 2.7 times as slow (above). A ray visits as many nodes and tests more triangles (13 against 9 per ray), because a card's box covers the whole twig, and each candidate hit reads the mask. One card per twig instead of two crossed was no faster. They are kept as an option.
* **A 64-voxel grid.** Marching 64 steps costs more than tracing the plant's triangles, so a finer level would only ever be slower. 32 it is.
* **Committing a voxel hit to Metal's ray query** (`commit_bounding_box_intersection`), so that the traversal skips what is behind it. The commit costs far more than the boxes it saves: on an M4 Max the open world's road views took 25–30 ms a frame with it and 9–12 ms without, the forest 5.6–13.8 ms against 4.7–9.6 ms. The shader keeps the nearest voxel hit and compares it with the query's triangle at the end. The forest's pictures are the same bit for bit.
* **Padding the parts' boxes for the strongest wind** (the custom tracer). It cost 0.3 ms with no wind at all. The boxes are padded by the current strength, and the assemblies' nodes refitted when it changes.
* **Keeping the leaf-fall limit in a register across the traversal loop** (the custom tracer). 0.7 ms a frame in the wind; it is computed where a leaf is tested.
* **Posing only the variants plants name.** plantWindKernel poses all of them in 0.08 ms; the refits are the cost.
* **Three or more refits to an encoder** crash the M1 Max's driver (SIGBUS), as four did before.

**Limitations:**
* The open world's plants stand still: they are in instance blocks, whose scene is still (its structure built once), so there is no wind there, and a change of season makes the scene again.
* Plants of the same phase bucket swing their boughs together (each still leans on its own); a plant's share of leaves is one of five steps.
* The wind refits every variant a plant within the sway reach names: on the M1 Max (Metal 3, two to an encoder) that is 2% of the moving forest's frame at 20 m (8% at 40 m).
* A plant traced as voxels only leans with the wind; its boughs don't move. Far trunks are as grainy as far crowns.
* Dead trees only lean. A patch of grass leans as one.
* The ground's colour map has a texel every 31 cm.

### Animated characters

The **Crowd** scene defaults to the service robot and the articulated humanoid from `Assets/Procedural/builder-character.proc.json` and `builder-human.proc.json`. Each robot uses its builder’s armor, joints and material palette. At scene load, the robot’s cooked proportions determine its joint pivots and stride length. Both designs play `Assets/Characters/Animations/Walking.fbx` in shared pose slots with staggered phases. Lanes alternate between the two models.

The **Characters** cast menu also offers the catalog’s generated people and the FBX mannequins. Set `cast=robots`, `cast=generated`, or `cast=library` in `METALRENDERER_SCENE` to select a cast. The mannequins load the characters in `Assets/Characters` and play the clips in its `Animations` folder, including idle, walk and run.


* **Poses are animated, not characters.** Everything here is ray traced, so a deformed mesh is not something a vertex shader does to an instance: it needs vertices of its own and an acceleration structure around them. The crowd keeps a pool of *pose slots* (`Crowd.swift`). A slot is one character playing one clip, or a cross-fade of two, from some point of its loop. Each frame the GPU animates every slot once, and every character in the square is an ordinary instance of one slot's mesh. A frame's cost follows the number of slots, not of characters: 131072 characters on 64 slots cost what 64 poses cost, plus a larger top-level tree. Characters on the same slot move in step, which a few dozen slots per clip hide well; a character that must move on its own takes a slot to itself.
* **A frame's work, all in compute** (`Shaders/Crowd.metal`, `CrowdSkinner.swift`):
  * `crowdPoseKernel`, one thread per joint and slot: the joint's skinning matrix. The thread walks up from its joint to the root (a skeleton is about a dozen joints deep), blending each rotation between two keys of the clip and, in a cross-fade, between the two clips.
  * `crowdSkinKernel`, one thread per vertex and slot: linear blend skinning of up to four joints, into the slot's range of the scene's position and normal buffers. Hits then read a pose's vertices like any mesh's (`MeshData.vertexOffset`).
  * Metal refits the slots' bottom-level structures: a pose keeps its triangles, so its structure keeps its shape and only the boxes move. Only one is built per character, and every other pose takes that tree, refitted into a structure of its own. (The custom tracer, since removed, refitted its own trees in a kernel, `crowdRefitKernel`.)
  * Then the top-level structure, as for any moving instance.
* **Motion vectors.** The skinning keeps each slot's previous positions, and a hit on a deforming mesh interpolates them for the point's previous position (`MeshData.prevOffset`). The denoisers, the upscalers and the reuse passes then reproject limbs the way they reproject moving objects. Without it they throw a moving limb's history away, and limbs come out at traced resolution. Both offsets are compiled in only for a scene that has a crowd (`DEFORMING_MESHES`, with the scene's light types): read at every hit of every scene, they cost the trace 7% in the stress hall; now the other scenes trace the code they always did and render the same images, bit for bit.
* **Import** (`FBXReader.swift`, `SkinnedCharacter.swift`): a reader of binary FBX written for this, with no dependencies.
  * The file is memory-mapped and never copied. A node is a 24-byte record of offsets, names are compared as bytes, and what isn't wanted is stepped over by its end offset: a clip file carries a whole copy of its character's mesh that is never touched.
  * Arrays are inflated once, when asked for, straight into the Swift array they become, on all cores. The six files are read at the same time.
  * The skeleton is matched by joint name (the files list the joints in different orders). Clips are retargeted to each character by its joints' rotations away from the bind pose, so X Bot, whose joint axes and bone lengths differ from Y Bot's, plays Y Bot's clips. A clip's travel is taken out and kept as its speed.
  * Coarser levels of the mesh come from `MeshSimplifier`, whose collapses keep a subset of the vertices, so skin weights carry over.
  * On this M1 Max the six files (12.6 MB) are read in 26 ms and retargeted in 2 ms; the levels of detail take 320 ms. All of it is then kept in one cache file, which loads in 3 ms.
* **What it costs** (`METALRENDERER_BENCH=crowd`: M1 Max, 640×400 upscaled 3×, cascades GI, 2048 FBX mannequins (`cast=library`), 64 poses and detail level 3 unless the row says otherwise, the animation running; ms):

  | Custom tracer (since removed) | skin | blas | tlas | trace | frame (Metal 3) | frame (Metal 4) |
  |---|---|---|---|---|---|---|
  | 8 poses | 0.04 | 0.26 | 0.35 | 3.24 | 8.5 | 7.4 |
  | 64 poses | 0.43 | 1.23 | 0.14 | 3.46 | 10.8 | 8.4 |
  | 256 poses | 1.02 | 4.57 | 0.14 | 3.55 | 15.5 | 10.8 |
  | 256 characters | 0.45 | 1.21 | 0.07 | 2.39 | 9.1 | 6.9 |
  | 32768 characters | 0.42 | 1.25 | 0.47 | 5.05 | 13.6 | 11.1 |
  | 131072 characters | 0.29 | 0.96 | 1.07 | 5.26 | 13.9 | 12.8 |
  | 32 poses, full detail | 0.86 | 4.90 | 0.13 | 3.59 | 15.6 | 10.7 |

  * The pass columns are Metal 3's. A benchmark times each pass in its own command buffer, which costs the small passes a few tenths of a millisecond there: under Metal 4 the same 64 poses take 0.14 ms to skin and 0.68 ms to refit, and both grow in step with the pose count.
  * A pose's cost is its triangles: the refit is what a level of detail buys back (4.9 ms for 32 poses at full detail, 0.9 ms at level 3).
  * The CPU's share is 0.3 ms up to a few thousand characters, 1.1 ms at 32768 and 3.5 ms at 131072: a walker's transform is still written by the CPU every frame. On an M4 Max (release, the `cpu` column, 3 alternating rounds) it was 1.31 / 3.70 ms at 32768 / 131072 until the walkers, their records and their descriptors went through the instances' buffer, in parts on every core, with the meshes' structures' resource IDs kept: 0.80 / 1.72 ms (Metal 4: 1.10 / 3.45 → 0.57 / 1.45 ms). The frames are GPU-bound, so whole frames stay 4.1 ms; the images are the same.
  * **Metal's refits**, the only ones now, cost about 0.09 ms per structure on this GPU, whatever its size: 6.3 ms for 64 poses and 23 ms for 256, against the custom tracer's 1.2 and 4.6 ms above. Use fewer poses.
* **Checked** by `METALRENDERER_CROWD_CHECK=1` in every setting of the mode, under both APIs: the GPU's vertices are within 3 µm of the CPU's (and on the custom tracer, when it was there, no refitted triangle, box or bound was off). Metal 3 and Metal 4 render the same images.
* **The same picture every run.** A shadow ray stops at the first occluder its tree has, and the shadow filter takes that one's distance for the penumbra (`isVisibleBlocker`). Metal builds a pose's tree a little differently from run to run (these meshes, not the other scenes'; more often the more of them it builds, or with the GPU busy). With a tree built per pose the crowd on Metal's tracer came out as one of two pictures at 64 poses (31 pixels in penumbrae, up to 4 levels apart) and as a different one almost every run at 512. Now a character's first pose is built and the others are refits of it, so every pose has its triangles in the same order and only 2 builds are left to vary: the picture was the same in every run tried (16 each at 64 and at 512 poses, on an idle GPU and with three renderers at once, Metal 3 and Metal 4), frame times are within noise of before, and 512 poses load in 0.13 s instead of 0.18 s.
  * Didn't help: building the poses one command buffer at a time (one picture at 64 poses on an idle GPU; not at 512, nor with the GPU busy), an encoder or an unwaited command buffer per build, compacting them, a jitter of the vertices they are built from.
  * Shadow rays that take the closest hit also give one picture, whatever the trees: 0.05 to 0.13 ms a frame on an M4 Max.
* **Limits:**
  * Under Metal 4 the crowd needs a GPU with Metal 4 ray tracing (M3 and later): its refit is written the same way, through the Metal 3 queue, but has not been run.
  * A character has one material, so the bots' two colours (body and joints) are one tint each.
  * A walking row shares one motion and one size, so its members keep their distances; nothing steers around anything.
  * Cross-fades keep two clips at the same point of their loops, which is right for clips that start on the same foot.

#### The Mixamo library

`Tools/mixamo/download.py` fetches every Mixamo motion (about 2,450) baked on a character, as skinless 60 fps FBX files, into `~/MixamoAnimations/<character>/` with an `index.json`. The files stay out of Git.

1. Sign in at mixamo.com, run `copy(localStorage.access_token)` in the browser's console, then `pbpaste > ~/.config/mixamo/token`. The token lasts about a day.
2. `python3 Tools/mixamo/download.py --character "Y Bot" --character "X Bot"`. Each character takes one export at a time (about 7 s a clip, 4–5 h for the lot); the characters run in parallel. A rerun skips what is there, and after an expired token it resumes. `--limit`, `--query`, `--dry-run`, `--retry-failed` and `--list-characters` are for trials.

`MixamoLibrary.swift` reads the indexes (`METALRENDERER_MIXAMO`, or `~/MixamoAnimations`). A run loads only the clips it names, with the ones in `Assets/Characters/Animations`, and the cache keeps each set:
* `METALRENDERER_CLIPS="Zombie Walk, Samba Dancing, random:24"`: more clips for the crowd, which shares its pose slots over every clip. `random:N:seed` picks the same N each time.
* `METALRENDERER_ROUTINE="2hand Idle:3, Thriller Part 2"`: the muscles figure's programme instead of its dance, each clip for its seconds or its length once.

A name is a Mixamo name in any case, a part of only one name, or the start of the clip's id. Mixamo gives some different motions the same name (a man's and a woman's version); such a name means the first. `METALRENDERER_MIXAMO_ALL=1 swift test --filter MixamoLibraryTests` reads every downloaded file (all 4,892 of Y Bot's and X Bot's, 3.9 GB, in about 2 s on an M1 Max).

### Procedural city

The **City** and **City at night** scenes are generated: a seeded street grid of 1 to 100 blocks, and on every lot a building of its own (`CityPlan.swift`, `Building*.swift`, `Scene+City.swift`). Nothing is loaded; the same settings always build the same city.

* **The plan** (`CityPlan`): block sizes are jittered and the middle roads are avenues. A block's district decides its style: office towers in the middle, modern mid-rise and brick apartment blocks around them, old-town houses and warehouses at the edge, and one block near the middle is a park. Houses and apartment blocks stand shoulder to shoulder around their block with a courtyard behind; towers and warehouses stand free. Each lot knows what its four sides look onto (a street, open ground, a neighbour's wall).
* **A building** (`BuildingGenerator`) is made from its lot, style, height and seed:
  * **The plan and massing:** a rectangle, or an L, U, T or courtyard ring; towers stand on a podium and step in on their way up, and a mid-rise's top floor can stand back behind a terrace.
  * **The facades** are a split grammar: storeys, then a pier at each end and equal bays, then a tile per bay. Tiles: a recessed window (wall cut around it, reveals, frame with mullions and transom, sill, lintel, shutters), a glazed door onto a balcony (bars, a glass balustrade or a solid one), the front door with its step, a shop window under a sign and an awning, a warehouse's loading door. Ledges and the cornice run around the building, mitred at its corners. Party walls are blank.
  * **The tops:** a flat roof with a parapet and things on it (the stair's head, air handlers, a water tank, a mast), or a gabled, hipped or mansard roof (with dormers), chimneys through it. An L's two gabled roofs meet in a valley.
  * **Five styles** (old town, residential, warehouse, office, modern), each a set of ranges and palettes that a building draws from, so two of a style are related, not alike.
  * Nothing is laid flat on anything else, because coplanar faces show as noise when ray traced: walls are cut around their openings, and what projects is a box without its back.
* **Windows are real.** Every window has a pane of glass (see "Glass" below) in a frame, and behind it either a blind (drawn all the way, part of the way or not at all) or a room: a box with a floor, walls, a ceiling and a piece of furniture, half the building's depth at most. Shops are rooms with a counter and shelves. `rooms` sets the share.
* **At night** a share of the windows (`lit`) have a light on: the blind glows, or the room's ceiling lamp is on and its light falls through the glass onto the street. A building's lit blinds are one emissive mesh and its lamps another, so it is two mesh lights however many windows it has; a block's street lamps are one more. The scene asks for the light table whatever its light count (ReSTIR DI lights it, as in the Night market).
* **Meshes of several materials.** A building's walls, trim, frames, roof and rooms are one mesh: each triangle carries an offset to add to its instance's material index (`Scene.addMesh(_:uvs:materials:)`, `SceneShading.triangleMaterials`, compiled in only for scenes that use it). With a mesh per material, a ray that met a building walked a dozen trees with the same bounding box: the street view took 15.4 ms instead of 8.4.
* **Generated textures** (`ProceduralTextures.swift`): brick, plaster, concrete, roof tiles, asphalt, paving and metal panels, each a tiling base-colour map and normal map (the metal a roughness map too), 512 or 1024 pixels, made on all cores in 0.2 s the first time and kept as PNGs in `~/Library/Caches/MetalRenderer/textures`. They are near white: a building's own colour tints them, and UVs are in metres, so bricks are the same size on every wall. They go through the texture streamer like a model's. `textures=0` builds the city in flat colours.
* **Detail has a limit.** A building is kept under 60k triangles: a big one's upper storeys get windows without frames and sills, and a tall tower's get one ribbon of glass per wall.
* **Windows as modules** (`modules`, off by default). A window's shell (the sides of its hole, its frame, sill, lintel and shutters) is made once and placed at every window like it (`Building.Module`): its vertices and texture coordinates are its own corner's, snapped to 0.1 mm, so the same window anywhere is the same triangles, and the city keeps one mesh for each. A building is then an assembly of them and of its own mesh (its walls, roofs, blinds and rooms), as a plant is of its boughs, but rigid (`Scene.Assembly.rigid`): one variant, no wind, no leaves, no voxels, and the shaders walk its parts without the plants' code (`RIGID_ASSEMBLIES`, bit 19 of the features: three-level queries, `ASSEMBLIES`). A triangle's material is its slot's, so a module is the same mesh in every building whatever its colours. Its glass and its lights are instances of their own, as before.
  * 4 × 4 blocks: 364,000 triangles of the buildings' own and 353 modules of 23,000 placed 5,380 times, against 677,000; the BLASes 17.6 MB and the buildings' variants 1.6 MB, against 30.2 MB. The pictures are the same but for noise (RMS under 0.9 levels), and Metal 4 draws what Metal 3 does.
  * But on Metal's tracer the frames are slower (M4 Max, hardware ray tracing, medians of 3 alternating rounds, `modules=0` against `modules=1`): 2.85 → 3.09 ms from above, 3.21 → 3.55 from the street, 3.43 → 3.90 at the facade, 6.91 → 8.43 at night, 3.03 → 5.83 at 10 × 10 blocks. The glass and the cascades' rays take 21–140% longer: every building's ray goes down a third level, into a structure of its parts, whose boxes all lie inside the building's. (The custom tracer, since removed, measured the same on an M1 Max: 12–16% slower.) So it is a way to halve a city's memory, not to speed it up.
* **What it cost** (`METALRENDERER_BENCH=city`: M1 Max, 640×400 upscaled 3×, cascades GI, the custom tracer, since removed; ms):

  | | buildings | triangles | built in | trace | glass | reflections | ReSTIR | frame |
  |---|---|---|---|---|---|---|---|---|
  | 1 × 1 blocks | 10 | 0.07M | 5 ms | 0.82 | 0.48 | 0.48 | | 4.9 |
  | 4 × 4 (default), from above | 99 | 0.68M | 0.07 s | 1.22 | 0.88 | 0.77 | | 6.4 |
  | 4 × 4, from the road | | | | 1.82 | 1.85 | 1.18 | | 9.2 |
  | 6 × 6 | 309 | 1.8M | 0.2 s | 1.47 | 0.97 | 1.01 | | 7.1 |
  | 10 × 10 | 868 | 5.3M | 0.5 s | 1.66 | 1.09 | 0.77 | | 6.8 |
  | night, 4 × 4, from above | | | | 0.63 | 1.12 | 0.81 | 8.9 | 17.3 |
  | night, 4 × 4, from the road | | | | 1.02 | 2.89 | 1.16 | 12.8 | 26.1 |
  | night, 10 × 10 | | | | 0.93 | 1.38 | 0.78 | 9.4 | 19.3 |

  * "Built in" is the generator plus the custom tracer's trees (about half each); 10 × 10 has 75,000 windows, 8,200 of them with rooms.
  * By day the city has one light, the sun, and its frame grows slowly with its size: rays walk one tree per building.
  * At night it is 192 mesh lights of 8,900 triangles (1,706 and 58,000 at 10 × 10), and ReSTIR DI is most of the frame, as in the Night market.
  * On Metal's tracer, the only one now, 10 × 10 is 1,737 structures, 485 MB after compaction, 6.6 ms a frame, and Metal 4 draws the same images as Metal 3 (but see the limits).
* **Checked** by `CityTests`, `BuildingTests`, `PlantTracingTests` and `ProceduralTextureTests`: the plan's lots stand inside their blocks and apart; every style's meshes are valid over many seeds and lots (finite, unit normals, no triangle without area or, where textured, without UV area, inside the lot, under the limit); a building of modules is the whole building's triangles, slot by slot, and shares its windows' shells; a flat building has fewer triangles and as many windows; a city of modules is still, has rigid assemblies of one variant each and doesn't compile the plants' code; outlines close around their plans; a seed always builds the same city; the textures tile.
* **Interiors:** every building has floor plans and the one you come near its interior (see "The building editor").
* **Limits:** every building is unique but for its windows' shells (modules), so memory and load time grow with the city; the street grid is a grid; there is no night in the day cycle (the sun stays 12 degrees or more above the horizon, and the night scene is its own).

### Open world

The **Open world** scene has no edge: hills, woods, open country and cities, all of it a function of the seed and the place (`World.swift`). Nothing is stored that can't be made again, so the world is made a tile at a time around the camera and forgotten behind it.

**The world.**
* **Ground:** broad hills (2 km across, up to 90 m) with the Forest's rolling ground on top. Places are doubles, and the noise finds its lattice cell exactly however far out it is, so 50 km from the origin is as exact as the origin.
* **Cities:** at most one to a 4 km cell (the cell at the origin always has one), a disc of 300 to 900 m on ground levelled to its middle's height, with 300 m more for the hills to come back. Its streets are a grid in the world's axes, 84 by 68 m from block to block. A block is made from the seed and its place in the grid alone: its district by how far out it is, its lots, lamps and trees (`CityPlan(block:)`), its buildings by the City's generator.
* **A city's ground:** a block is built where all of it is inside the city's radius, and a 12 m street lies along every side of a built block, and the streets meet in a junction at each of its corners (`World.roads`): so the city ends at its last street, in a stepped outline, and the country begins there. The streets are sheets of asphalt 2 cm over the ground, with a broken line down the middle; where three or four streets meet, each has a zebra crossing and a stop line across the lane of the cars that come to the junction (they keep to the right). A block is paving inside a kerb of stone, with a lawn and a few trees in its courtyard where its houses stand around one.
* **Fields:** the belt of open ground around a city is fields, 30 m wide here and 250 m there (a noise decides), so the woods come up to the city in places. A field is a meadow, wheat, a green crop or ploughed earth, one or two to a cell of 128 by 96 m in the city's axes; the sown ones have their rows (a texture). Their sides are multiples of 16 m from the city's middle, which is one itself: they lie on the ground's cells at every level, so a field is the same field from 2 km as from its edge.
* **Roads between cities** (`World.Highway`): a road joins a city to the city of each of the four cells next to its own, where there is one.
  * **Where it runs.** It leaves a city by the end of the street through the city's middle, which makes that street's last junction one of four ways, and comes into the other city the same way. It is straight on at both ends and swings over from the one city's line to the other's between them, so it is a graph over its axis: one place across for each place along, and how far a place is from the road is a few multiplications. It stays between its two cities, inside their two cells. In 60 worlds (1,602 roads, 0.9 to 7 km long) no road comes within 670 m of another, away from the city the two share.
  * **How high it is.** The road lies on the broadest of the hills alone (the two widest of the hills' four waves), and leaves a city on the city's level, coming to its own over 700 m. So it is less steep than the country it crosses: the steepest stretch of the median road climbs 7%, that of nine roads in ten less than 11%, and the steepest of all 19% (where a city stands high over the country around it).
  * **The ground beside it.** Within 10 m of the road's middle the ground is the road's own, level across; beyond that it comes back to the country's over a bank 36 m wide, or 2.5 times what the road is over or under the country there (120 m at most). So the road goes through a hill in a cutting and over a valley on an embankment, and both are slopes of grass. The 10 m are meadow; trees stand on the banks but not within 11 m of the road's middle, and grass grows up to a metre from the asphalt. A road's heights and bank widths, one of each every 16 m, are worked out once and kept with the `World`.
  * **Its asphalt** is 8 m wide (12 m where it leaves a city, narrowing over 24 m), in pieces of 8 m along the road's axis, each cut at the tile's sides: a tile has the part of the road that is in it, at every level. At levels 0 and 1 the ground's cells under the asphalt are the road's own planes (its heights change on the lines of the coarsest cells, and the 10 m of level ground cover the 4 m cells that reach under the asphalt), so a piece lies flat, 2 cm over the ground, with a line along each edge and a broken one down the middle. At level 2 the cells are 16 m, wider than the level ground: there a piece is cut along the cells' triangles too, and each part lies on its triangle. The first 12 m from the city's junction are a street's, with its zebra crossing and its stop line.
  * **Checked** (`METALRENDERER_BENCH=worldroads`): its ten pictures are bit-identical with a cold cache and a warm one, and on Metal 3 and Metal 4 (on the custom tracer, then the default); without the cache the nine stills are, and the flight differs by an RMS of 0.2 levels (its scenes come a few frames later). The two tracers' means agree within 2%. A tile a road runs straight across has 256 more triangles at levels 0 and 1 and 144 more at level 2; the 289 tiles around the first city are made in the time they were, and the views of `world` and `worldground` cost what they did. Every other scene's pictures are the bytes they were.
* **Checked** (`METALRENDERER_BENCH=worldground`): its eight pictures are bit-identical with a cold cache, a warm one and none, and on Metal 3 and Metal 4 (on the custom tracer, then the default); the two tracers' means agree within 1.5% (within 0.1% in the views of the streets; the ones with woods in them differ as the tracers' trees do). The roads, the paint and the kerbs are 0.4% more triangles in the nine tiles around the camera; the tiles are made in the time they were, and the day's and the night's views cost what they did.
* **Woods:** one candidate tree to each cell of a 4 m grid over the whole world, from random numbers of that cell's own, so asking for another piece of the world moves no tree. Woods and open country alternate over half a kilometre; conifers stand higher and on slopes, oaks low, birches at the woods' edge. Bushes and ferns grow in patches under the trees and grass in the open, up to a city's last street; none on a road, and none in a sown field. No tree stands in a city's fields, or beside a road between cities.

**Tiles** (`WorldTile.swift`) are 256 m squares at three levels of detail: the camera's tile and its eight neighbours whole (ground cells of 1 m, buildings with their glass and their rooms), the tiles to about 1 km with 4 m cells and buildings without glass, made flat (`BuildingSpec.Detail.flat`: what stands out of their walls as its front faces alone, their rooms dark unless lit; 6.56 → 6.50 million triangles around the first city, its BLASes 294 → 291 MB, the far views within RMS 3.1 levels and their means within 0.14%), the rest to 2.2 km with 16 m cells and a box for each building. A city's roads are in the tile of the middle of their cell of the grid, at every level; their paint is left out at the last, and the kerbs are a level-0 tile's. A road between cities is cut at the tiles' sides, and lies on each tile's own ground. Trees are placements at every level (which plant of the library, where, how turned): the far ones are the voxels the plants already have. A tile's ground has a skirt down its sides, which hides the step to a neighbour of another level; neighbours of the same level share their edge's heights and normals exactly, because both ask the same function at the same places.

A tile is a file once made (`~/Library/Caches/MetalRenderer/generated/world-<seed>-v<version>/<level>/<x>_<z>.tile`, a section file: its meshes' arrays, its materials, its trees: the plants standing on it), keyed by the world's settings and versions. A city's tile is keyed by the share of its windows that are lit as well, and has its lights (see "The day and the night" below); the country's is the same whatever that share is. A file written for the custom tracer also has the tree over each of its meshes; nothing reads those now. The files count against the cache's cap like the rest of that folder (`METALRENDERER_CACHE_MB`): a tile read is marked as used, and the first one written in a launch starts the sweep of the files used longest ago (before, only an unoptimised build's caches started it).

**The scene** (`Scene+World.swift`) is one moment of the world: the 289 tiles around the camera's. When the camera is a quarter of a tile into another one, the renderer makes the scene around that one in the background (the tiles the two share are kept, the new ones come from their files or are made) and swaps it in; what the frames have gathered (the upscaler's and the denoisers' histories) holds, since the world is in the same place. The scene's own instances are the tiles' chunks and the ground cover; a tile's trees are a group of instances with a name (`Scene.InstanceGroup`), which the scene only makes if the renderer doesn't have it.

**A tile crossing costs no frame.** Everything of the next scene is made off the main thread, and the swap between two frames takes 0.1 ms:
* **The scene's buffers and structures are made where the scene is** (`SceneBuffers.swift`): geometry, instance records and the acceleration structures, built on a command queue of their own (the frames' queue runs its command buffers in order, and a frame would wait behind a build).
* **A mesh keeps its structure from scene to scene.** A tile's chunk or a plant of the library is the same triangles in every scene that has it, and says so by a name (`Scene.meshNames`); Metal's per-mesh structure of a named mesh is handed to the next scene. A crossing builds the 43 meshes that are new (100 MB as built, 50 compacted) instead of all 370 (760 MB).
* **And its buffer.** Such a mesh is in a buffer of its own (`MeshBlock` in `SceneBuffers.swift`): its positions, normals, UVs, indices and its triangles' materials one after the other. The next scene takes the blocks of the scene being drawn by their names and fills only the new ones, and a block goes when the last scene that has it does. A hit finds a mesh's vertices through an address in the mesh table (`MeshData.block`), compiled in only for a scene with such meshes (`STREAMED`, with the scene's light types): the other scenes trace the code they did and render the same images, bit for bit, and so does the world with safe math (`METALRENDERER_MATH=safe`; with fast math the other code rounds differently: 0.11 levels RMS).
* **And a tile's trees stay as they are.** They are the same instances in every scene that has the tile, at any level of detail, for as long as the scene's origin stays; the renderer keeps what it made of a group in a block (`InstanceBlock` in `SceneBuffers.swift`), and a crossing makes the blocks of the 17 tiles that are new: 22,000 trees of 360,000. (Every plant of the library is added to a scene first, in the library's order, so a block's records name the same meshes and materials in the next scene.) The scene keeps one structure over all its instances, so what a block holds is its part of that: the block's records in a buffer of its own, and its instances' descriptors. The next scene copies its blocks' descriptors into one buffer (52 MB) and builds its structure over them, in the background as before. A descriptor carries its instance's id (the block's number and the instance's place in the block), a hit returns it (`user_instance_id`) and finds the record through a table of the blocks' buffers (`TILED`, compiled in for such a scene only). An id is the same in every scene, so what goes by it (which leaves let the light through) no longer changes at a crossing. (The custom tracer, until it was removed, kept a tree per block, and the tiles' files carried the trees over their meshes: the rows and notes below that name it.)
* **Nothing in the world moves**, so its instances are written once and Metal's structure over them is built once, in the background, for tracing rather than for a fast build and refits. That goes for every scene in which nothing moves (`Scene.isStill`): the Forest (its plants baked, as they were on Metal's tracer then), the City and the Valley traced 9 to 13% faster for it (3.02 → 2.68, 2.03 → 1.85 and 1.77 → 1.54 ms), the world 30 to 35% (5.4 → 3.7 ms from the start). Their pictures differed from before in the pixels where two surfaces coincide (another tree picks the other one: at most 0.15 levels RMS, fewer than one pixel in ten thousand more than 8 levels off).
* **The textures stay as they are streamed**: every scene of a world has the same textures in the same order, and takes the streamer and what it has mapped from the scene before. (A new streamer's first frame spent 25 ms in the kernel mapping its tiles.)
* **The buffers are used once before the swap** (a copy of a few bytes from each, on the build queue): the first command buffer to name a buffer pays for bringing it into the GPU's memory map, 5 to 12 ms for these, and that would be a frame.
* **The replaced scene is let go of on another thread**: freeing its buffers and arrays took 13 ms.

**Memory.** A scene borrows its tiles' meshes instead of copying them (`Scene.BorrowedMesh`): a tile's arrays are its file's pages, mapped, and the renderer copies them from there straight into the mesh's block, once. The plants' baked meshes are lent the same way by the library, which is kept from scene to scene. So at a crossing only the new tiles are added to what the GPU holds, and the peak is the scene, the new tiles and a second structure over the instances; before the tiles had buffers of their own it was two whole scenes. The scene itself no longer has an array of its trees: 0.3 GB less at any time. Under Metal 4 the residency set lets go of a replaced scene's buffers eight frames after the swap, not 600: it held every scene of the flight below, 14.9 GB at the peak against Metal 3's 8.1.

Measured on an M4 Max, a flight of 60 m/s across two tile crossings (`METALRENDERER_BENCH=world METALRENDERER_BENCH_ONLY="flight 3x"`, medians of three runs; the benchmark loads the world's next scene as the app does):

| | The swap, on the main thread | The longest frame | Made in the background | Memory at the end | Peak |
|---|---|---|---|---|---|
| Metal's tracer, Metal 3, at first | 184 ms | 201 ms | 200 ms | 7.7 GB | 8.1 GB |
| ...the scene made in the background | 0.1 ms | 17 ms | 163 ms | 3.2 GB | 4.4 GB |
| ...and the tiles in buffers of their own | 0.1 ms | 20 ms | 140 ms | 3.2 GB | 3.9 GB |
| ...and their trees in blocks (now) | 0.1 ms | 22 ms | 74 ms | 2.9 GB | 3.4 GB |
| Metal's tracer, Metal 4, at first | 202 ms | 222 ms | 214 ms | | 14.9 GB |
| ...the scene made in the background | 0.1 ms | 18 ms | 164 ms | 3.2 GB | 4.5 GB |
| ...and the tiles in buffers of their own | 0.1 ms | 20 ms | 140 ms | 3.2 GB | 3.9 GB |
| ...and their trees in blocks (now) | 0.1 ms | 20 ms | 72 ms | 2.9 GB | 3.5 GB |
| Custom tracer (since removed), at first | 34 ms | 54 ms | 509 ms | | 8.2 GB |
| ...the scene made in the background | 0.1 ms | 20 ms | 382 ms | 3.6 GB | 5.0 GB |
| ...and the tiles in buffers of their own | 0.1 ms | 11 ms | 236 ms | 2.6 GB | 3.2 GB |
| ...and their trees in blocks | 0.1 ms | 11 ms | 182 ms | 2.3 GB | 2.9 GB |
| ...and the tiles' own trees in their files (now) | 0.1 ms | 11 ms | 65 ms | 2.0 GB | 2.5 GB |

* Memory is the process's footprint (`footprint`, and `/usr/bin/time -l` for the peak). On Metal's tracer at the end: the scene's geometry 0.64 GB, its instances 0.19 GB, its structures 0.56 GB, the renderer's own targets 1 GB, and 0.3 GB of the process's arrays.
* **The rest of those arrays is memory the system's allocator holds on to.** A large array that is freed stays in the footprint until the system wants it back (a gigabyte allocated and freed in a test program was still counted six seconds later). So every array a scene makes and drops counts as if it were kept, and arrays of a new size every time pile up: before the tiles and plants were borrowed and the instances' array rounded to a step, 12 km of flight held 2.7 GB of them; now 0.95 GB, flat.
* The longest frame is one of those drawn while the next scene is being made: its builds share the GPU with the frames.
* Over 12 km at 150 m/s (52 scenes, `METALRENDERER_BENCH=shot METALRENDERER_SCENE=world METALRENDERER_FLIGHT=150,0,20 METALRENDERER_SHOT_FRAMES=4800`) the peak went from 5.1 to 4.4 GB on Metal's tracer under Metal 4 and from 5.1 to 3.3 GB on the custom one with the tiles in buffers of their own, and to 3.6 and 3.0 GB with their trees in blocks; no frame failed on either, with the residency set letting go after 16 frames. With the tiles' own trees in their files the custom tracer's peak is 2.6 GB, and a scene of that flight is made in 61 ms at the median (120 ms the first time over the route, when the files Metal's tracer had written there were given their trees); Metal's tracer is where it was (63 ms, 3.7 GB).
* **What a frame pays for the blocks:** nothing measurable on the GPU (the world's eight benchmark views, four alternating rounds against the build before: within 0.1 ms on both tracers, no view with the same sign in every round on the custom one). The CPU declares the blocks' buffers to every pass that traces, 370 on Metal's tracer and 630 on the custom one: 0.04 ms more a frame (0.07 → 0.11 ms on the custom tracer, whole frames).
* **What a frame pays for the trees' blocks.** On Metal's tracer the eight views are within 0.07 ms of the build before under either API (three alternating rounds; most views change sign from round to round), and the CPU declares 290 buffers more: 0.01 to 0.04 ms a frame. The custom tracer's shaders are the ones it had, and its tree is another: the rays visit 12% fewer top-level nodes over the eight views (a tile's ground and buildings, large boxes, are no longer among its trees low in the tree). From the ground its frame is 0.1 to 1.0 ms shorter (the start 10.2 → 10.0 ms, the woods 13.8 → 12.8), from the air 0.1 to 0.15 ms longer (the flight 8.46 → 8.60; four alternating rounds).
* An unoptimised build (Xcode's Run) makes a scene in 0.3 s on Metal's tracer and swaps it in in 0.2 ms; 1.2 s before the trees were in blocks, and at first 4 s and a stall of 0.2 s. On the custom tracer it took 51 s over the first scene's trees, once, and cached them, a file to a mesh (`tree-<hash of its vertices>.sect`, 0.5 GB for a scene). Now they are in the tiles' files, which either build reads whoever wrote them: with them there, an unoptimised build launches in 6.6 s (8.9 s with the cache of trees) and makes a crossing's scene in 2.2 s (8.8 s), the rest being its slow loops over the instances' trees. A tile it makes itself has its trees built by those loops, as slowly as before.
* **A tile never seen costs the custom tracer what it did.** Over a world with no files yet (another seed, a flight into a city): a scene made in 196 ms at the median against 199, the first scene's tiles and trees in 0.53 s against 0.56, the peak 4.6 GB against 4.8. The crossing that brings in a city's tiles takes 0.41 s against 0.34: a tile's chunks' trees are built one after the other by the thread that makes the tile, where the tracer built all the new meshes' at once. The tiles' files of that flight are 2.6 GB instead of 1.3.
* **Making a tile is 2.4 times as fast** (0.32 → 0.13 s for the 289 around a city, a city tile at level 0 in 70 ms instead of 165), on either tracer: every part added to a tile's mesh reserved room for exactly that part (`reserveCapacity` in the loop), so the arrays were copied whole for each of a city tile's thousands of parts, instead of growing by doubling. It showed when a change to how the file is written made the same loop take twice as long.
* A tile's file is written from the chunks' arrays where they are (`SectionFile.Writer`, a section in parts), not from one array of each kind put together first and then a copy of the whole file: two copies of a tile fewer in memory while it is written, and the peak of a first visit on Metal's tracer is 5.1 GB instead of 5.6.
* **Ruled out:**
  * One buffer for all the tiles with a range for each, which needs no change to the shaders: a buffer counts whole once the GPU has used it (1 GB made and 64 MB of it written: 1.19 GB of footprint after one copy out of it), so the room kept for the next tiles would be memory held all the time.
  * A tile's buffer over its mapped file, with no copy: Metal takes a read-only mapping (`makeBuffer(bytesNoCopy:)`) and reads it right, but its pages count as the process's once the GPU has used them (a 256 MB file: 0.17 GB after a kernel read a part of it, 0.32 GB after a structure was built from it). It would save the copy, 24 ms for a whole scene, and no memory.
  * The trees' addresses in a table that the traversal reads on entering an instance, as virtual geometry's are: 1.6 to 2.4% of the custom tracer's frame. In the instance's record it costs nothing.
  * Buffers Metal doesn't track (`hazardTrackingModeUntracked`): declaring them costs the CPU the same.
  * A structure for each tile's trees under the scene's on Metal's tracer (instancing in two levels, `max_levels<3>`), which would leave a crossing only the new tiles' to build. A test program with 366,000 instances in 289 tiles traced camera, shadow and bounce rays 1.7 to 1.95 times as long through the two levels as through one structure (2.36 → 4.08 ms from the ground, 1.33 → 2.58 ms from 40 m up); the tag alone, on the one structure, cost 13 to 23%. So the one structure stays, and is built again at every crossing: 25 ms of the GPU, in the background.
  * A tree for each tile's trees that the custom traversal enters as it enters an instance (a table of the trees and of their instances' records): a ray makes two more turns of the loop for every tile it passes, and the trace took 15 to 25% longer (the flight: 3.21 → 4.00 ms) though it visited fewer nodes. The tiles' nodes copied into the scene's tree cost a crossing the copying and the trace nothing.
  * The blocks' records in buffers of their own on the custom tracer too, as on Metal's. With the instances' ids in a table for the hit to look up, the cascades' rays took 5 to 8% longer (1.85 → 2.00 ms from the start); with the ids in the traversal's own records, 12 to 18%. The same table costs Metal's tracer nothing measurable.
  * The scene's tree over whole blocks (a ray across the world enters one after the other), over parts of 64 or 256 instances (as few nodes as with 16, and no faster than the one tree was), and with a part counted as its instances when the tree is built (the same tree at the start, a worse one 50 km out: 46 nodes a ray for 42).
  * The new tiles' trees built in a step of their own, every chunk's at the same time, between making the tiles and writing them. The crossing into a city took as long (0.34 to 0.37 s against 0.36), and so it did with a tile's chunks' trees built at the same time inside the tile's making (a loop over every core leaves the loops inside it one core each, so a big chunk's tree is one core's work either way); a first scene, made 64 tiles at a time so that its tiles and trees aren't all in memory before any is in a file, took 0.77 s instead of 0.48.

Measured on an M4 Max (`METALRENDERER_BENCH=world`, `METALRENDERER_WORLD_TEST=1`):

| | |
|---|---|
| A scene around the first city | 289 tiles, 6.4 million triangles, 355,000 trees, 14,000 to 31,000 bushes, ferns and grass patches |
| Making all 289 tiles (first visit) | 0.13 s on every core; a city tile at level 0 takes 70 ms and has 0.4 to 0.8 million triangles |
| A scene around the next tile | see "A tile crossing costs no frame" below |
| A frame in flight, 640×400 → 1920×1200, cascades | 3.8 ms on Metal's tracer (8.1 ms on the custom tracer, since removed) |
| A frame from the start, 960×600 native, cascades | 10.2 ms on the custom tracer |
| A flight of 2.75 km at 150 m/s | twelve scenes, one move of the origin, no failed frame on either tracer or API |

**Range and precision.**
* **The scene's origin follows the camera.** The world's places are doubles and tile numbers; a scene's coordinates are floats from a tile's corner, its origin. Once the scene's middle is 8 tiles (2 km) from that corner, the next scene takes a corner near its middle, the camera is moved by the difference, and the frames' histories start again. No coordinate is beyond 4.3 km, where a float steps by half a millimetre. A scene 50 km out renders as one at the start does; the start rendered with its origin 2.9 km away has the same mean brightness; no pixel of its sky or its city is more than 8 levels off, and 1% of the pixels are, all in its grass and bushes (thin geometry; a float's rounding of where it stands is the likely cause, not checked further).
* **Haze.** The froxel fog ends at 150 m; beyond it the same height fog goes on at 0.4 of its density (`Haze beyond`, above), so the hills fade over 2 km and the horizon is the haze's colour: where the tiles end doesn't show.
* **The sun's light map** (what GI rays take the sun's shadow from) covers 384 m around the camera and follows it in steps of 16 m; what is off the map is in the sun. Camera rays trace their shadow rays as everywhere.
* **Clouds** are where the world has them, not where the scene's origin is: the sky's observer is the camera, and the cloud shadows' square is 4.6 km around it, so that shadows on the ground lie under their clouds wherever the camera goes (by construction; not compared in a picture).
* The fog's noise repeats every 8 m, which divides a tile, so the fog stays as it is when the origin moves. The wind's gusts do not: the plants swing to another phase after a move (every 2 km at the soonest).
* The camera's speed goes to 100 m/s (320 with Shift).

**The day and the night.** The world's day is 240 s (`Heavens`, in `World.swift`), and all of it is there: morning, noon, sunset, dusk, a night under the moon, dawn. The sun goes round as it does at 48° of latitude in late spring: 60° up at noon, under the horizon for four tenths of the day, 24° under it at midnight. It rises over +x and passes over -z. The moon is across the sky from it: up before the sun sets and until after it rises, 37° high at midnight. The clock starts in mid-morning, and `Time of day` moves it: 41% later the sun sets, 60% later it is midnight.
* **One light from the sky.** The scene's sun light is the sun while any of its disc is over the horizon, and the moon after that; the moon's light comes up as the sun sinks from the horizon to 6° under it. So nothing that reads "the sun" changed: the shadow rays, the cloud shadows, GI's light map and the disc the camera sees are the moon's at night.
* **The sky has both.** The atmosphere is lit by that light and by a second source (`SkyParams.glow`): the sun under the horizon, once the moon is the light. The sunset's glow stays in the west as the sun goes down and dies with it (at 18° under, the second march stops), while the moon's sky comes up. The stars come out between 3° and 10° under.
* **The eye adapts, in the lights.** Exposure is fixed, and by its numbers a sunset is a hundredth of noon: dusk would be over as it begins. So the sun's light, on the ground and in the sky, is turned up as it sinks (`Heavens.adaptation`): by 2 at 6.7°, by 8 as it sets, by 128 from 6° under. The moon's light is a twentieth of the sun's, and the night's atmosphere is lit five times as much as that moon would light it, so that the sky lights the ground about as much as the moon does. This is a curve of the sun's height, not a measurement of the picture: the lamps and windows emit what they do in the City at night, and look faint against a sunset and bright at midnight because what is around them changes.
* **A tile is the same by day and by night.** A city's street lamps and its lit windows are in its tiles always, as the City at night's are in that scene: a share of the windows (`lit`) are a lit blind or have a lamp in the room behind them, the lamps' heads are in the tiles to 1 km, and where a building is a box, from 1 km on, its lit windows are moved out along their normals onto the box: a city on the horizon at night is its windows. What emits has a colour as well, which is what it looks like switched off: a lit blind is a drawn blind, a room's lamp a white panel, a far building's windows are its wall. So a tile is made once, and nothing changes shape at dusk.
* **The lights come on by the sun's height** (`World.lightOn`, `Scene.setCityLights`): the street lamps between 2.5° and 0.5°, and each window material at a time of its own between 3° up and 6° under (a building's lit blinds are one material, a chunk's room lamps another: the buildings light up one after the other over the 11 s that takes). Two things change with it. The material's emission, which is where a hit and a sampled light point both take what they emit. And the light table's brightness of the light's triangles (`radianceLum`), which is what a pixel picks its light by: a light that is off is never picked, so it costs the picked ones nothing. The alias table the candidates are drawn from stays as it was built, for the lights' full power.
* **The scene has the lights from 6°.** By day the scene's one light is the sun, nothing samples a tile's lights and the frame costs what it did. From the sun's 6° over the horizon in the evening until it is back there in the morning, the scene is one with the nearer tiles' lights as its mesh lights, lit through the light table (`SceneSettings.worldLit`, the renderer's to set by the clock, as it sets the tile). It is made as at a crossing, in the background, and every tile is kept: 40 ms on either tracer, 3 s before the first window comes on.
* **A tile has its lights in its file.** What emits is not a mesh of its own: a lit blind is a triangle of its tile's chunk like any other, with an emissive material among the chunk's 256. The tile's lights are the triangles of a chunk that have one such material (a building's lit blinds, the rooms' lamps of one colour, the tile's lamp heads): the records the shaders sample, each with its share of the light's power, and the light's power, bounds and mean normal, put together once when the tile is made (`WorldTile.lights`, the same code that makes a scene's own mesh lights). A scene takes them as they are (`Scene.addMeshLight`), so a crossing copies the new tiles' records and builds the light table over them; nothing walks the tiles' triangles again.
* **A mesh light names its material.** A mesh light was an instance with one material; now its record has the material's place from its instance's first (`Light.axis.w`, 0 for every other scene's), which the two places that read a light point's emission add. That is all the shaders needed: a hit on a lit window shades it by its triangle's material as it does any triangle of a chunk.
* **Which lights are sampled:** everything lit in the camera's tile and its eight neighbours, and the street lamps of the tiles to 1 km, so the streets seen from above are lit as far as they have lamps. Further out, and for the windows and rooms of the tiles between, what emits is seen and lights only what a GI ray from there happens to hit. Around the first city that is 300 to 670 mesh lights of 23,000 to 56,000 triangles; in the middle of a city of 889 m (seed 3), 650 to 770 of 100,000.
* **A crossing starts the lights' reuse again.** The light picks name a light by its place in the scene's table, and the next scene's table is another: they start from nothing in the first frame of a new scene, where by day they carry over. The upscaler's and the denoisers' histories hold as by day (and so does the sky, which is not drawn again for the next scene).
* **Haze at night.** The fog is on at night as by day, so the far tiles fade into the night's sky as they do into the day's. It is lit by the moon and the sky alone (`Lights scatter in it` is off for this scene): with the lamps and windows in it, a froxel's one light sample a frame scatters in blotches, which is why the City at night has no fog at all. A lamp has no halo for it.
* **Checked:** the 24 pictures of `METALRENDERER_BENCH=worlddusk` are bit-identical on Metal 3 and Metal 4 (custom tracer), the two with the clock running through the change of scene among them, and the two tracers' means agree within 0.4%. The first frame of the scene with the lights is no brighter or darker than the next (`METALRENDERER_SHOT_SWAP=0` against `=1` and `=30`: the means fall by the 0.3 a frame the setting sun takes). A flight of 3 km at 150 m/s while the dusk goes by makes 16 scenes; its longest frame is 18 ms on the custom tracer and 29 ms on Metal 4 with Metal's tracer and a resident's life of 16 frames, and none fails. (The first such flights had one frame of 0.8 and 1.5 s: a scene with other features, glass or mesh lights or neither, needs other pipelines, and the first time ever those are compiled a benchmark waits for the kernels' variants. The app makes them in the background, and Metal keeps them.) Every other scene's picture is bit-identical to the build before.
* **Cost**, on an M4 Max at 640×400 upscaled 3×, the first city from above and from a street: by day 6.9 to 7.7 ms and 5.0 to 5.5 ms on the custom tracer, 3.5 to 3.8 and 2.8 to 3.0 on Metal's with Metal 4, as before (the day's four views and its flight are within 0.2 ms of the build before, and a crossing is its 62 ms). With the lights 12.9 to 13.7 and 10.8 to 11.3 ms, 6.7 to 7.0 and 5.7 on Metal's: every pixel draws its light from the table and traces its shadow rays (ReSTIR DI). Sunset and sunrise are 14.5 to 15.0 and 11.0 to 11.6 ms, 8.5 to 8.8 and 8.3 to 8.7 on Metal's. The change of scene at dusk is made in 31 to 45 ms (111 ms in an unoptimised build) and installed in 0.3 ms.

**Limits** (the open world is not finished):
* A crossing still builds the structure over all the scene's instances, from 52 MB of descriptors copied together (25 ms of the GPU, with two structures held for a moment). Only a structure per tile under the scene's would leave a crossing its new tiles alone, and that costs every frame (see "Ruled out"). The ground cover is made again with every scene. That, the new tiles' meshes and the scene itself (0.01 to 0.02 s) are the 0.07 s above.
* The open world's plants stand still: no wind there (see "Generated plants").
* **They are baked into meshes while no leaves have fallen** (`Scene.bakesPlants`; from autumn, when leaves fall, or with leaf cards or far voxels asked for, they are assemblies, which drop leaves). An assembly's third level of instancing made every ray that meets a plant cost about twice as much on an M4 Max's ray-tracing hardware. Baked, whole frames are 13 to 17% faster (Metal 3: the start 3.97 → 3.37 ms, a street 3.36 → 2.93, the woods 3.50 → 2.92, the flight at 3x 5.49 → 4.65; Metal 4 12 to 15%), a crossing's scene is made in 2.1 s instead of 2.8, and its longest frame is 36 ms instead of 180 to 200. It costs memory: the scene holds 1.31 GB on the GPU instead of 0.87 (geometry 575 MB instead of 389, instances 135 instead of 70, structures 602 instead of 409). The pictures are the same but for which leaves show their far side's light (it goes by the triangle's number, which baking changes; with opaque leaves the start and the aerial view are within 0.9 levels RMS, the woods 1.7, in the leaves of the hedges and crowns). Where plants move (the Forest, the valley) they stay assemblies. Baked, the Forest's still frame would be 25% faster (8.18 → 6.17 ms, its camera rays 1.33 → 0.69 ms), but of the 2 ms about 0.45 is the three-level query type itself (forced on over baked plants: 6.19 → 6.61 ms) and the rest the rays that walk a third level. So baking only the plants beyond the wind's reach would win back part of the 1.6 ms (the rays that meet far plants) while the queries keep their type, and the scene would hold both forms of every plant: not done. Nor tracing only the GI rays (the cascades, reflections) through a still, baked copy of the plants, with a structure of its own: at most what baking every plant saves those passes, 0.54 ms of the Forest's 8.18 (its cascades 1.52 → 1.10 ms, reflections 0.82 → 0.70) and 0.18 of the valley's 5.0.
* Lights come on by material: a building's lit blinds together, and all the lit rooms of a chunk. A window that is lit is lit all night.
* While the scene has the lights and the sun is the light, sampled lights run for the sun alone; and a sun near the horizon is dear on either path, its shadow rays crossing the whole scene. Sunset and sunrise are the dearest frames of the day.
* The eye's adaptation is a curve, the moon is always full, the stars don't turn, and no cloud is lit from below after the sun has set for the ground.
* At night a street's lamps go on as its tile comes within 1 km, and the windows of the tiles beyond the camera's neighbours light nothing but by GI; ReSTIR draws lights for pixels no light reaches.
* A road joins two cities only if their cells are next to each other: a city with no such neighbour has no road out of it. Roads meet nowhere but in a city, and there is no bridge and no tunnel: a road crosses a valley on a bank and a hill in a cutting, and is up to 19% steep. Every street is 12 m and every road between cities 8 m, with no cars, no signs and no traffic lights. A field is a colour and its rows: the wheat doesn't stand.
* Outside the fields the ground changes material in cells: 1 m next to the camera, 16 m at the edge of sight.
* GI sees no sun shadows beyond 384 m of the camera.

### Showcase

One model of `Assets/` on a set made for it, seen through a lens. Pick the scene "Showcase (one model)", then the model in the Model popup under it; each model brings its own fog and lens settings, as a scene does.

| Set | Models | What is in it |
|---|---|---|
| Crypt | golem, harpy | A stone hall; a low sun (or moon) through three tall windows lays shafts across ground mist and through the model |
| Forge | demon, steampunk warrior | Dark brick, a glowing pit with a flickering light, embers rising into a column of smoke |
| Underwater | submarine | Dense blue-green water, five swaying shafts from the surface, sand, rocks, kelp, bubbles; the model drifts and bobs |
| Neon | battle maiden, cat robot | A glossy black floor between coloured light panels, tube strips, a scanner beam sweeping the model, haze |
| Workshop | owl, lab bench | A room at dusk: the sun's shaft through a window, a desk lamp, glowing jars on shelves, a stuttering tube light, dust in the air |
| Sanctum | sorceress, fantasy character | A round dais under one beam from high above, a ring of columns, a glowing cloud, runes circling the model |
| Studio | any other model | A dark cyclorama |

* Every set has the same rig round the model: a polished plinth with a glowing ring, a key spot from high in front, whose beam shows in the fog (the model's shadow cuts a dark shaft behind it), and two spots high behind it for its outline, their beams meeting at it in the fog. Most models turn slowly on the plinth.
* Particles (embers, bubbles, dust, runes) are small emissive shapes only camera rays meet (`maskLights`): they glow and bloom, but cast no shadows and light nothing, so they cost no light samples.
* The camera frames the model from its bounds: three-quarters from the front, slightly below its middle, the model filling about 70% of the frame's height.
* A model is found by a part of its file name, without regard to case. A model with no look of its own (any `.glb` you add to `Assets/`) gets the studio. The looks are a table in `Showcase.swift`: a new model is one row.

**The lens and the finish** (`Shaders/Post.metal`, the "Lens and finish" settings) work in any scene. Every scene opens with Unreal's defaults (`PostSettings.unreal`: histogram exposure at middle grey plus a stop, bloom 0.675 with no threshold, vignette 0.4, no grade) or its own look; the benchmarks keep the look from before (`PostSettings.classic`, `METALRENDERER_LOOK=app` or `Config.appLook()` for the app's) so their scores stay comparable with the tables here. The motion blur (0.5 of a 30 fps frame, as Unreal's) is the first of them: a tile's fastest motion and a reconstruction along it (McGuire et al. 2012). They run on the frame's light at the output resolution, after the composite or after MetalFX's denoising scaler, before and after the tone curve:
* **Depth of field:** each pixel's blur circle grows with its distance from the focus (`aperture` is its radius in output pixels far behind it, at most 24). A gather of up to 64 taps on a golden-angle disc, each tap counted where its own circle reaches the pixel and spread over its circle's area, so bright points become discs; a tap behind a pixel can't blur over it, so a sharp model keeps its edge against a blurred background. Focus 0 is autofocus: the median depth of a patch at the centre of the frame, eased in over about ten frames.
* **Bloom:** six halvings from half the output size (13 taps; the first with a soft threshold and Karis's average, so a lone bright pixel doesn't flicker into a blob), then back up with a tent filter, mixed in before the tone curve.
* **Chromatic aberration**, **vignette** and **film grain** (luminance-weighted, new every frame) finish the image.

`METALRENDERER_SCENE="showcase,showcase=owl"` starts in the showcase (`showcase=` takes a part of a file name; without it, the first model). `METALRENDERER_POST="bloom=0.08,threshold=1,aperture=6,focus=0,vignette=0.35,grain=0.015,ca=0.0015"` sets the lens in any scene. `METALRENDERER_BENCH=showcase` renders every model on its set as the app shows it, paused at t = 5 s; then the first model without the lens, at 0.75× without MetalFX (the lens on the composite's light) and with the camera moving. `METALRENDERER_BENCH=showcasevideo` records a video's frames instead: each model for 6 s, the camera orbiting it, every other frame of the 60 Hz clock saved as a JPEG (`<setting>/f0001.jpg` and on, 30 fps) for ffmpeg to join. `METALRENDERER_GALLERY="owl|demon"` picks the models.

### Glass

Window glass is thin and clear, or tinted: the camera sees through it and sees its mirror reflection, and to light it isn't there.

* Glass is an instance mask (`Scene.maskGlass`); its material's albedo is the tint. Shadow, GI and reflection rays only meet geometry, so sunlight falls into rooms and a room's lamp lights the pavement, with no change to those kernels.
* `traceKernel`'s camera ray doesn't meet it either: the G-buffer holds the surface behind the pane, so direct light, GI, ReSTIR, the denoisers and the reflection pass light and filter that surface as usual.
* `glassKernel` (`Shaders/Glass.metal`) runs right after the trace: the camera ray again, against the glass alone, as far as the surface the trace found. For up to 4 panes it multiplies what comes through, (1 − Fresnel) × tint each, into the G-buffer's albedo, F0 and emission; for the first pane it traces one mirror ray, lights its hit with one light sample, and adds Fresnel × that to the emission.
* It is compiled in only for scenes with glass (a bit of the light-type constant), so every other scene draws what it drew, bit for bit, at the same speed.
* **Why a pass of its own:** `traceKernel` is short of registers. With the panes' rays inside it, every pixel of the city traced at a third of the speed (13.6 ms a frame from the road against 10.4); with only the ray through the panes inside it, as one call in a loop, the two kernels together were still 0.3 ms slower. One glass mesh per wall instead of per building changed nothing.
* **Cost:** 0.2 to 1.9 ms by day (the table above), more at night, when the mirror ray's hit draws its light from the light table.
* **Limits:** no refraction; glass doesn't tint or dim the light that passes it; the reflection's one light sample is filtered only by the upscaler (among many lights it is held low, so a dark pane doesn't sparkle); reflections off other surfaces see the room, not the pane.

### SDF shapes

A shape is a list of up to 32 nodes, joined one after the other: `((n0 op1 n1) op2 n2) …` (`SDFShapes.swift`). An instance places a shape the way an instance places a mesh, with any transform, and it can move. The **SDF shapes** scene (`METALRENDERER_SCENE=shapes`, `Scene+Shapes.swift`) has a row of primitives, a row of cut and blended shapes, a baked torus knot, and two glowing shapes that light the room.

* **Nodes.**
  * A node is a primitive: sphere, box (rounded), torus, capsule, cylinder (rounded), capped cone, or a baked grid.
  * It is placed by a rotation, a translation and a uniform scale, so its distances stay distances.
  * Its op is union, subtract or intersect. With a blend radius `k` the join is smooth: a polynomial smooth minimum, never more than k/4 below the sharp one.
  * Its material is an offset from the instance's. A union's surface takes the nearer node's material, and a cut face takes the cutter's.
* **Tracing.** Each shape has a structure of one box, as far plants' voxels do. Metal's intersection queries hand the box to the shader, which sphere-traces the shape inside it, in the instance's space, with `sdfMarch` (`Shaders/SDF.metal`), and never commits the hit:
  * The march stops within 0.1 mm, plus 0.1 mm per metre along the ray, well inside the 1 mm that a ray leaving a surface starts off it.
  * A ray that starts inside a shape meets the inside surface, as rays meet both faces of triangles.
  * Shapes with blends or grids step at 0.8 of the distance; exact ones at the full distance. A ray gives up after 128 steps.
  * The march returns the hit's normal (a tetrahedral gradient) and its material. Everything after the hit (`traceSurface`, every pass) needs nothing more from the shape: no buffers, no second march.
* **Baked grids** (`SDFVolume.swift`). A mesh is sampled about 64 times along its longest side, with two cells of room around it, and stored as `half`s.
  * The distance is exact, to the nearest triangle.
  * The sign is a vote of three. A sample is inside if an odd number of faces is crossed counting along x, y and z, in at least two of the three. A mesh with a few holes or doubled faces still has its inside right.
  * Outside the grid the distance is a bound: the distance to the grid plus the least of its face samples.
  * Grids are cached by a hash of the mesh (`GeneratedCache`).
* **Glowing shapes are lights.**
  * A shape whose material emits is turned into triangles: surface nets, each vertex moved onto the surface and then 0.15 of a cell outward. These triangles become an ordinary mesh light, so ReSTIR, the light tree, the light table and the fog sample it unchanged.
  * Because the triangles lie just outside the surface, a shadow ray to a point on them never meets the shape first.
  * A shape of several materials gets a light per material that emits.
* **Textures.** An SDF hit has no UVs. Base colour, metallic-roughness and emissive textures are projected along the instance's three axes, once per unit, and blended by the normal (triplanar). There are no normal maps.
* **Compiled in only where used.** A scene without SDF shapes compiles none of this (bit 22 of the light-type constant) and traces what it traced before. In a scene with shapes, every ray is an intersection query, as with far plants' voxels.
* **Limits:**
  * Shapes can't be in instance groups.
  * A node's scale is uniform.
  * A shape's nodes don't animate; its instance does.
  * Thin features under about 2 mm can be skipped by the 1 mm offset of a ray that leaves a surface.

### Physics

Rigid bodies that are SDF shapes, joints between them (ragdolls), particles and cloth, simulated on the GPU (`Physics.swift`, `Shaders/Physics.metal`), with the same steps on the CPU as their reference. The **Physics** scene (`METALRENDERER_SCENE=physics`, `Scene+Physics.swift`) is an arena:
* `bodies` shapes of every kind drop in layers onto a ramp, a tower of blocks and each other, and a heavy ball rolls in at the tower's foot;
* `particles` balls pour into a bin, heap up and spill over its rim;
* a cloth (`cloth` vertices a side) hangs by two corners from a rod and falls over a ball;
* a torus knot baked into a distance grid stands on a pedestal; it is a static collider like the rest.

The scene list's keys are `bodies=96`, `particles=2048`, `cloth=36`, `substeps=16` and `physics=auto|gpu|cpu`.

The **Ragdolls** scene (`METALRENDERER_SCENE=ragdolls`, `Scene+Ragdolls.swift`) drops `ragdolls=24` ragdolls in layers over the top of a staircase, lying across it and thrown forward: they tumble down the steps and pile up against posts and a bench at its foot. Each ragdoll is 11 bodies (`Scene.addRagdoll`): a pelvis, a chest, a head, upper and lower arms and legs, all capsules but the head, joined by 10 joints. It shares the physics scene's look, `substeps` and `physics`.

The scene has a look of its own that leaves the GPU to the simulation (`RenderSettings.usePhysicsLook`, applied with the scene's other defaults and by benchmarks moved to it):
* no GI and no reflections;
* traced at 0.375 of the window, upscaled 3× to 1440×900.

On the M1 Max a frame then renders in 5 ms instead of 15. The breakdown of the 15: reflections 4.7 ms, radiance cascades 2.9, and the trace and the upscaler, which the smaller frame cuts from 6.6 to 4.7 ms. Nothing in the scene is metal, since a metal without reflections renders black. The panel can turn GI and reflections back on.

* **XPBD with small substeps** (Müller et al. 2020, Macklin et al. 2019):
  * A step is 1/60 s of `substeps` substeps (16), one solver iteration each.
  * A substep moves every body by its velocity, pushes its contacts apart (static friction holds them), takes the velocities from how far the bodies went, then applies dynamic friction, restitution, and rolling and spinning resistance (4 mm and 2 cm × the normal force; without them a ball, a cone or a lying cylinder rolls or spins on the spot for ever).
  * Contacts are solved **Gauss-Seidel by colour**. Once a step the pairs with contacts are coloured so that no two of a colour share a body (Jones-Plassmann: in rounds, each pair that outranks its uncoloured neighbours, by a hash, takes the lowest colour they don't have). The pile takes 9–15 colours, and each substep solves them a colour at a time, every pair's contacts one after another, in place. Averaging each body's contacts (Jacobi) instead rocked resting bodies: a tilted box's one penetrating corner took the whole correction.
  * Small substeps are what make a GPU-friendly solver stack. At 8 substeps a tower of 8 crossed layers sinks through the floor; at 12 it holds to 3 mm.
  * **Sleep.** A body that has moved less than 5 cm/s, and turned its mass slower than 2 cm/s, for half a second falls asleep once the bodies it has contacts with have been still for half as long. Both are measured over each step from where it began (its velocities say little at rest: they are what the last substep's kicks left). Its mass's turning is its turn rate times its radius of gyration about the turn, at most 15 cm: 0.13 rad/s for a body that size or more, more for a ragdoll's forearm turning about its length (it jittered at 0.27 rad/s that way, 1 cm/s at its surface, and a pile of ragdolls never slept; at 0.08 rad/s, 24 ragdolls took 48 s). Something touching it wakes it only when it moves faster than 10 cm/s or turns its mass faster than 4 cm/s (0.27 rad/s at 15 cm), so a neighbour settling beside it doesn't, nor a thin limb jittering. (Without the cap, a tower's long blocks needed to be stiller than before, and never slept.) The physics scene's 96 bodies are all asleep by 12 to 22 s.
* **Collision is one path for every pair** (`PhysicsCollide.swift`):
  * A shape is a distance in its body's space plus surface samples, each a small sphere. A sphere is one sample; a capsule is five along its core; a box is its corner and edge spheres (its rounding); any other SDF shape is 64 points of its surface, its boxes' corners first.
  * A pair's contacts are each side's samples against the other's distance. That is exact for spheres and capsules against anything, and for anything against a plane.
  * Two flat-sided shapes also step down one's field along the other's surface, from each side. That finds an edge across an edge, which no corner is in.
  * The distances are exact formulas for spheres, capsules, boxes and planes (their gradients too: a box's inside takes its nearest face's normal). Every other shape uses its field, so CSG, blends and baked meshes collide like the primitives.
  * Contacts are kept as Bullet keeps a manifold: four at most, the deepest always, the rest for the most area. They share one normal where they roughly agree, so a corner on a corner doesn't push sideways.
  * Contacts are found at the start of a step, with a speculative margin for how far the pair can close in a step, and anchored in each body. A sphere's anchor is its centre, so it stays under the sphere as it rolls.
  * They are found again every 4 substeps for the pairs that had contacts and of which a body moves. Found once a step, a turning body's contacts stayed where it had been: a cylinder rolling on its rim sank a stale contact into the floor, and the push out of it launched it at 1.2 m/s. Every 8 substeps isn't enough (a pile is a third awake at 12 s).
* **The GPU's step** (one serial "physics" pass, ahead of the acceleration structures):
  * A hash grid over the bodies' bounding spheres, from per-bucket linked lists.
  * Each body's partners, the nearest 16, with static colliders first so a crowded body never drops the floor. (Keeping the lowest-numbered 16 instead, a tower's middle blocks dropped a body dragged into them, and it passed through.)
  * Each pair's contacts, a SIMD group a pair: the lanes test 32 samples at a time, and the manifold takes them in the samples' order.
  * Each run of 4 substeps in one threadgroup, after the narrow phase: barriers stand in for dispatches. The step's first run colours the pairs (a counting sort by colour), and each substep solves a colour's pairs a thread a pair. Pairs the 64 rounds leave would be solved by one thread in entry order; the scene leaves none.
  * Then a pose kernel writes every body's and particle's instance record (and Metal's descriptor) where the steps left it.
* **The same every time:**
  * Nothing adds floats atomically. No two pairs of a colour share a body, so the order within a colour doesn't change a bit.
  * A pair is solved only if both of its bodies keep it among their nearest. The colours see a pair through both bodies' lists, and one that only the lower body kept took a colour beside the higher one's other pairs: two threads moved that body at once, and a pile of 512 bodies (or 24 ragdolls) ran differently every time after a second.
  * Two GPU runs are bit-identical, and the GPU's steps match the CPU's within 0.1 mm for half a second. Further on, a pile tells float rounding apart.
  * Going back in time replays from the start, so a benchmark's still at 5 s is the same however it was reached.
* **Particles** are small balls, each an SDF sphere instance.
  * They find each other in a grid of their own and collide at the same substeps: with each other (Jacobi, averaged, with friction so they heap) and with the static colliders and bodies.
  * A particle in contact that went slower than 10 cm/s over a substep stays where it was (Macklin et al. 2014's particle sleeping), unless a body is pushing it or it is a cloth's. Without that the averaged pushes kept a heap fizzing: half its particles still moved at 12 cm/s after 6 s.
  * The bodies push the particles; the particles don't push back.
* **Cloth:**
  * Its vertices are particles whose distance constraints (stretch, shear, bend) are coloured once, so no two of a colour share a vertex. Each substep solves them a colour at a time (Gauss-Seidel).
  * Air drag damps it. Pinned vertices never move.
  * It collides with the bodies and static colliders, not with itself or the particles.
  * Its mesh is a deforming mesh like the crowd's poses. The pose kernel writes its vertices, last frame's (for motion vectors) and its normals, and Metal refits its structure.
* **What it costs** (M1 Max; the physics scene's first 5 s moving, a step a frame, 16 substeps, 2048 particles and a 36 x 36 cloth; `METALRENDERER_BENCH=physics`):

  | Bodies | "physics" pass (GPU) | Whole frame (GPU, the scene's look) | CPU instead (render thread, per frame) |
  |---|---|---|---|
  | 96 | 5.9 ms | 11 ms (90 fps) | 17.5 ms |
  | 512 | 11.7 ms | 19 ms | |
  | 2048 | 41 ms | 52 ms | |

  * Coloured Gauss-Seidel, the contacts found 4 times a step and the particles' rest cost 1.24–1.4× the Jacobi solver's 4.6 / 9.6 / 21 ms, which never let the pile rest (2048 bodies: 26 ms).
  * Keeping each body's nearest partners rather than its lowest-numbered took 2048 bodies from 26 to 42 ms: their pile has up to 9,000 pairs touching (14–18 colours) that were partly dropped before, and passed through each other.
    * Colouring every partner pair rather than those with contacts took more than 32 rounds: the pairs left over went to one thread, and 2048 bodies took 364 ms.
    * Colouring again at every refresh settles a pile a few seconds sooner, at 7.3 / 15.8 / 36 ms.
  * What made it fast before:
    * Every substep in one threadgroup: with three dispatches a substep, 16 substeps cost 6.6 ms for 96 bodies.
    * A SIMD group per pair in the narrow phase: 0.8 to 0.35 ms.
  * At thousands of bodies one threadgroup runs out of threads: the next thing to try is dispatches per stage above a size, measured against it.
* **Joints** (a ragdoll's; Müller et al. 2020's positional and angular constraints):
  * A joint holds a point of each of two bodies together. A **ball joint** keeps the angle between their axes within a cone (a shoulder's leans out and forward from the arm hanging down, a hip's forward) and their twist about them within a range; a **hinge** keeps its axes together and its turn about them within a range (elbows bend one way, knees the other). The pose the bodies are built in is every angle's 0.
  * Each substep solves them before the contacts, a colour at a time (they never change, so they are coloured once: a ragdoll takes 4), twice over. Once over left a whipping chain's anchors 2.5 mm apart, twice 0.55 mm. Before the contacts, so that static friction undoes what the joints slid a resting body along; after them, a ragdoll's chest crept a little every substep and never slept. The contacts then have the last word: at the hardest landings in a pile the anchors part by up to 8 mm for a moment, and by 0.2 mm at rest.
  * A joint's limits are angles taken with `atan2`, corrected by the whole excess, about the axis that moves them back.
  * Damping (6/s) slows two joined bodies' relative turning, each body turned about the joint with its velocity, by their inertia about it. Slowing only their turning about their centres hardly slowed a head swinging on its neck: the joint gave it back from how the head still went round it. At 6/s a pile of 24 ragdolls sleeps by 15 s; at 2/s by 27 s.
  * Two bodies a joint joins don't collide (`info.w` holds the body a body hangs from); every other pair of a ragdoll does.
  * A ragdoll sleeps and wakes whole: if one of its bodies is awake (or held) at a step's start, they all wake, and none sleeps while any can't. One asleep would hold its joints still under the others.
  * Elbows and knees go 0.1 rad past straight, so that the pose they're built in isn't on a limit, where float rounding decides whether they're pushed back.
  * What ragdolls cost (M1 Max, the ragdoll scene's first 5 s moving at the physics look; `METALRENDERER_BENCH=ragdolls`):

    | Ragdolls (bodies) | "physics" pass (GPU) | Whole frame (GPU) | CPU instead (render thread, per frame) |
    |---|---|---|---|
    | 8 (88) | 2.0 ms | 5.5 ms | 2.4 ms |
    | 24 (264) | 2.9 ms | 6.9 ms | 6.4 ms |
    | 96 (1056) | 7.1 ms | 12.5 ms | |
* **Grabbing.** A click on a body grabs it where the cursor meets it: the ray is sphere-traced through each body's distance, from the poses the frame was drawn with (on the GPU, the 3-frames-late snapshot). A drag moves the grab point on a plane through it facing the camera, and the scroll wheel moves it nearer or farther. Each substep pulls the point 3 % of the way to the target, through the body's inverse mass and inertia there, so a body held off its centre swings and hangs; its velocities fade at 8/s while held, so it doesn't swing about the cursor. Contacts are solved after the pull, so a held body can't be pushed through the floor. Release lets it go with its speed, so a flick throws it. The GPU reads the grab from a small buffer per frame slot.
* **The CPU's copy** of the bodies comes from a snapshot the pose kernel writes per frame slot. It is read once the slot's frame is done: three frames late, but the same three every time.
* **Backend.** `auto` steps on the CPU below 64 bodies and particles, where a dispatch costs more than the work, and with fractured objects at any size (Destruction, "Big worlds on the GPU": the CPU's steps are as fast or faster there, and run beside the frame). Then the CPU writes the instances, and a cloth is uploaded each frame for the GPU to draw.
* **Checked:** `PhysicsTests` covers:
  * resting, stacking, bouncing (restitution), sliding or holding on a slope (friction);
  * crossed bars' edge contact;
  * mass properties;
  * particles heaping and a ball pushing through them;
  * cloth hanging without stretching and draping over a ball;
  * picking, a grab lifting a box and letting it go, a dragged box knocking the tower over, and a hold on the GPU against the CPU;
  * coming to rest: the scene's pile asleep and still (CPU, and GPU at 20 s), at least 7 of 8 drops of each body shape (on the floor and on a box) asleep within 6 s, the tower not drifting, a box on a ramp not creeping, a particle heap still;
  * and `RagdollTests` covers joints: a swinging chain's anchors within 1 mm, a hinge and a ball joint stopped at their limits (within 0.03 rad), joined bodies never partners, six ragdolls tumbling down the stairs with their joints holding and asleep within 24 s, one sleeping and waking whole and lifted by a hand, and on the GPU the drop against the CPU, two runs of a pile bit-identical, and 24 ragdolls all asleep at 25 s (15 s here);
  * GPU against CPU, and two GPU runs.
* **Limits:**
  * Rigid bodies and SDF shapes only: a triangle mesh collides through a baked grid.
  * Particles and cloth don't push the bodies.
  * No cloth self-collision. Joints are rigid: no motors, springs or breaking, and a ball joint's cone is round.
  * A pair is coloured, and its contacts refreshed, only if it had contacts at the step's start: one that first touches mid-step waits for the next step. A fast thin shape can still pass through a thin one.
  * Glowing bodies' lights follow the CPU's copy, three frames late.
  * Going back in time replays from the start without the grabs.

### Hair and fur

Strands of hair simulated on the GPU (`PhysicsHair.swift`, `Shaders/Physics.metal`), with the same steps on the CPU as their reference, drawn as Metal's round curves and lit by a hair BSDF (`Shaders/Hair.metal`). The **Hair and fur** scene (`METALRENDERER_SCENE=hair`, `Scene+Hair.swift`) drops `fur=6` furry bodies (balls, a rounded box, a capsule) at the top of a ramp to roll down it, beside a mannequin with long hair on a stand (a ragdoll held at its pelvis and chest), swaying, in a gusting breeze. It shares the physics scene's look, `substeps` and `physics`.

* **Guides and drawn strands** (as TressFX has them): a few thousand guide strands are simulated, each 6 to 12 vertices from a root its body holds, and around each guide `hair=12` strands are drawn (`Scene.addHair`: roots spread over the body's surface, grown out along its normal and combed over). A drawn strand is its guide offset across it (in a frame carried along it), drawn in toward it by the tip (clumping) and curling about it: `physicsHairCurvesKernel` writes their control points every frame, as the cloth's vertices are written.
* **A step** (`PhysicsWorld.stepHair`, `physicsHairKernel`), after the bodies' substeps (the strands never push a body back, as the particles don't), as many substeps as theirs, each strand one thread's, its vertices one after another (no colouring; every run the same):
  * the root follows its body, its pose between where the step began and where it ended;
  * the other vertices move by their velocities, which the air (2/s) takes toward the breeze, and gravity;
  * **global shape**: each is pulled toward where it rests on its body, stiffest at the root;
  * **local shape**: each segment is turned about its middle toward its rest direction as the segment before it carries it (curls stay curls as hair hangs). Turning only its far end, as follow-the-leader moves vertices, made a stiff strand flutter at a metre a second: a load that follows the strand's own turn;
  * **length**: follow-the-leader from the root (Müller et al. 2012): each vertex at its length from the one before, then pushed out of the bodies and static colliders near the strand (8 at most, with friction);
  * velocities from how far the vertices went, less half of how far the next one was moved to keep its length (DFTL's damping: without it a loose strand never settles; at Müller's 0.9, with the shape's pulls, a tilted fur strand kept a zigzag at half a metre a second).
  * Stiffness is how fast a shape springs back (rad/s): a substep pulls (ωh)² of the way back, so gravity bends a strand by about g/ω² whatever the substeps. Fur is 80 rad/s at the root and 30 at the tip (a strand out sideways sags 9 mm); long hair 10 at the root and 0 at the tip, 4 locally. (TressFX's share of the way a substep: 1% held long hair against gravity to a millimetre at 16 substeps.)
  * A strand on a sleeping body stops once no vertex has gone 2 cm/s over a step, and wakes with the body.
* **Curves** (MSL 3.1 or later: `HAIR_CURVES`): a drawn strand is round Catmull-Rom segments of 4 control points, its first and last points phantoms past its ends, its radius tapering to the tip. A group of strands is one mesh with no triangles (`Scene.addCurves`): everything that reads triangles skips it, its control points sit in the scene's vertex buffer (last frame's after everything, for motion vectors), and Metal's structure over them (`MTLAccelerationStructureCurveGeometryDescriptor`) is refitted every frame with the deforming meshes'. The ray queries meet curves where the scene has them (`HAIR_CURVES`, feature bit 20: `curve_data` queries, `CurveLevels`), and a hit on one (`HIT_CURVE`) is a surface from the segment's point and tangent at the curve's parameter, its normal out from the axis.
* **The hair BSDF** (Chiang et al. 2016, as pbrt-v3's `HairBSDF`): R, TT and TRT lobes and the rest, each a longitudinal spread shifted by the cuticle's 2° tilt, Fresnel and the pigment's absorption (from the strand's colour, Chiang's fit), and an azimuthal logistic; β_m = β_n = 0.3. Light between strands, most of a pelt's colour, which a path tracer gathers and the lobes leave out, is a stand-in: Kajiya-Kay's diffuse at 0.7 of a Lambert surface's. A hair material is `addHairMaterial` (params.z = -1); its pixels keep their tangent in the G-buffer's alphas (albedo.a and geoNormal.w + 2) and the offset across the strand comes back from the normal, so every kernel that lights the visible surface lights strands by the BSDF: the references' light loop, MegaLights and Sampled, mesh lights and ReSTIR DI. A shadow ray toward a light behind a strand starts 2 mm along it, out of its own curve.
* What hair costs (M1 Max, Metal's tracer in software, the hair scene's first 5 s moving at the physics look; `METALRENDERER_BENCH=hair`). The scene has 4,781 guides (32,172 vertices: 700 on each furry body, 581 on the mannequin's head); the head draws 1.5 times as many strands a guide as the fur:

  | Strands a guide | Drawn strands (control points) | Curves' refit ("blas") | "physics" pass (bodies and hair) | Trace | Whole frame (GPU) |
  |---|---|---|---|---|---|
  | 4 | 20,286 (186,000) | 1.7 ms | 2.8 ms | 10.2 ms | 16.8 ms |
  | 12 (the default) | 60,858 (550,000) | 4.0 ms | 3.0 ms | 16.8 ms | 26.2 ms |
  | 24 | 121,716 (1.1 M) | 7.4 ms | 3.3 ms | 23.0 ms | 35.8 ms |

  The same scene on the custom tracer (since removed), without its strands, rendered in 4.4 ms. Stepped on the CPU instead (`physics=cpu`, 4 strands a guide), the bodies and the 4,781 guides take 10.2 ms a frame on the render thread; the GPU's whole "physics" pass, bodies and hair, takes 2.8 to 3.3 ms. The curves are refitted every frame, paused too.
* **Checked:** `HairTests` covers a strand's segments within 3e-6 of their length in a gusting breeze, long hair hanging, fur keeping its shape (upright still, sideways sagging 9 mm), roots following a spinning body to 1e-5 m, hair falling over a ball onto the floor without sinking into either, strands resting and waking with their body, the breeze blowing hair, the scene's curve meshes, and on the GPU the first steps against the CPU, two runs bit-identical, the drawn strands against the CPU's to 5e-7 m, and the fur at rest; and the BSDF's white furnace (1 within 1%) and its highlight 2α off the mirror direction.
* **Limits:**
  * No hair-hair collision (strands pass through each other), and the hair never pushes a body.
  * The BSDF is evaluated for direct light only: GI on hair (and hair seen in GI's bounces) is Lambert, and reflections skip it. The physics look has GI off.
  * Area lights light a strand from their middle.
  * The roughnesses are the same for every hair material (the G-buffer keeps no more).
  * Velocities from positions over a substep: the GPU's rounding parts its hair from the CPU's by millimetres in five steps, as two swinging pendulums would.
  * Fur squeezed between two resting bodies keeps stirring by millimetres a step (11 strands of 2100 in the test).

### Soft bodies

Jellies, simulated as tetrahedral lattices on the GPU (`PhysicsSoft.swift`, `Shaders/Physics.metal`), with the same steps on the CPU as their reference, and drawn as their shapes' surfaces bent with them. The **Soft bodies** scene (`METALRENDERER_SCENE=softbodies`, `Scene+Soft.swift`) throws `soft=16` of them (balls, rounded cubes, capsules and pucks, every fifth a stiffer rubber one) onto a landing at the back of the studio, to flop down steps, squeeze past pegs and pile up; `cells=6` sets their lattices' fineness. It shares the physics scene's look, `substeps` and `physics`.

* **The lattice** (`SoftModel`): a cubic grid over an SDF shape, `cells` cubes along its longest side (at least two thirds as many along its shortest), each cube kept whose centre is inside the shape shrunk by a particle's radius (0.35 of the spacing) and none of whose corners is far outside it, and cut into six tets along its main diagonal (Freudenthal's, so neighbouring cubes share faces). Its corners are particles; those on its outside are moved onto the shrunk shape, so that their balls reach the shape's surface. Each shape's lattice is made once and placed per body.
* **A substep** (in the particles' substeps, `PhysicsWorld.solveTets`): every edge a link (XPBD distance, with the cloths' links, coloured with them), then every tet's volume (XPBD on six times it, Müller et al. 2020), a colour of tets at a time (no two of a colour share a particle: 29 colours), both with Macklin et al. 2016's damping of what moves along them (3 s for the links), and the air's 0.3/s. A jelly's links give (compliance 4e-3), a rubber one's hardly (2e-5); the volume almost not (1e-9: fully rigid, linear tets lock and a jelly stands stiff).
* **Collision** is the particles': a soft body's particles meet the static colliders, the bodies, loose particles and other soft bodies' particles, not their own body's. Unlike a heap's particle, a soft body's takes its pushes summed (averaged, the floor's push halved a box's shoving it, and a jelly on another sank 3 cm into it) and at up to 10 m/s rather than 3 (a box sliding at 3 m/s pushed it no faster than it came). One-way, as the cloths: a soft body never pushes a body back.
* **Drawing**: the shape's surface (surface nets, 20 cells along its longest side) is a deforming mesh, as the cloths' are. Each of its vertices is where the tets it and its ring's vertices are in put it, averaged (`physicsSoftMeshKernel`): it is a little outside the lattice, and one tet alone creases the surface where two bend apart; any rigid motion stays exact. Its normal is the triangles' around it (`physicsSoftNormalsKernel`), not a tet's own deformation's (which shaded the creases). Metal refits its structure with the other deforming meshes'.
* What soft bodies cost (M1 Max, the soft body scene's first 5 s moving at the physics look, on the custom tracer, since removed; `METALRENDERER_BENCH=soft`). Each body is 63 to 275 particles at 6 cells (the cube most), and 1,800 drawn vertices on average:

  | Soft bodies (particles, tets) | "physics" pass (GPU) | Whole frame (GPU) | CPU instead (render thread, per frame) |
  |---|---|---|---|
  | 16 (3,036, 9,864) | 6.3 ms | 10.0 ms | 35 ms |
  | 48 | | 20.6 ms | 91 ms |
  | 128 | 49.8 ms | 55.0 ms | |
  | 16 at 10 cells | | 32.0 ms | |

  The same scene paused renders in 3.7 ms. The steps are most of it: every substep in the one threadgroup the bodies' run in (16 substeps of 14 link colours and 29 tet colours, a barrier each), so from a few dozen jellies the work no longer spreads over the GPU. A threadgroup per soft body for its links and tets is the next thing to try.
* **Checked:** `SoftBodyTests` covers the lattice (every tet the right way out, each link once, the balls reaching the surface), the colours sharing no particle, the drawn surface at rest where the shape is (to 1e-5 m, its normals the shape's), a jelly dropped on the floor at rest within 8 s with its volume within 0.3 % and its drawn surface within 2 mm of the floor, a soft jelly sagging more than a rubber one, a jelly dropped on another landing on it without their balls passing into each other's, a heavy box shoving a jelly along without it sinking in, a jelly crushed to 40 % of its volume recovering, the scene's meshes, and on the GPU the first 20 steps against the CPU (within 2 mm: the rounding parts them as the jellies land), two runs bit-identical, the drawn surfaces against the CPU's to 5e-7 m, and the scene at rest at 15 s.
* **Limits:**
  * One-way: a body lower than a jelly goes through it (the jelly can't lift it, and its particles squeeze round it), and resting on a jelly a body sinks to the floor.
  * No self-collision: a soft body folded onto itself passes through itself.
  * Contact is the lattice's balls: the drawn surface can dip a few millimetres into what it rests on, and a heavy jelly slides off another.
  * A jelly settles over several seconds (the scene, by about 15 s); there is no sleeping.
  * The drawn surface still undulates a little where a jelly is squashed hard.

### Muscles and skin

Flesh on skeletons: soft tissue held to bones, with muscles in it that contract as the joints they cross bend, under a skin (`PhysicsFlesh.swift`, `PhysicsRig.swift`, `PhysicsSkin.swift`, `Shaders/Physics.metal`), on the GPU with the same steps on the CPU as the reference. The **Muscles and skin** scene (`METALRENDERER_SCENE=muscles`, `Scene+Muscles.swift`) has the crowd's Y Bot dance on the spot, three hip hop dances and two breakdance freezes, in a ring of a dozen balls, and throws `fleshragdolls=3` ragdolls with flesh down steps at the back. It shares the physics scene's look, `substeps` and `physics`.

* **Two kinds of skeleton.** A ragdoll's bones are its bodies (Physics). The character's are **kinematic bodies**: shaped to the mesh's vertices each bone moves most in the bind pose (a limb a capsule from its joint to the next, 85 % of them inside; the trunk, hands and feet rounded boxes; the head a sphere), and moved by a **table of poses**, a row a step, baked before the first from its clips (`CharacterRig`: 2.5 s idle; Hip Hop Dancing, Breakdance Freeze Var 2, Hip Hop Dancing (1), Breakdance Freeze Var 3 and Hip Hop Dancing (2), each once and whole; 2 s idle again; half-second crossfades; 48.3 s and round again). It dances on a spot: the freezes' travel (0.24 and 0.31 m/s, taken out of their keys when they were retargeted) is put back as they dance and taken back a little every step over the routine, so the table repeats, and the character strays 1.3 m from its spot at most. Both backends read the same rows and blend between a step's two the same way, so they agree bit for bit, and a replay from the start is the run again. A kinematic body has no mass: what touches it, it pushes, carries along by friction (from how far it went that substep) and wakes, and nothing moves it (`kinematicBit`; it pairs with no static and no other kinematic body).
* **The flesh** (`addFlesh`) is a soft body's lattice (`SoftModel`, 3.5 cm by default) over the figure's bones' shapes blended together (the ragdoll's grown by 1 cm; the head, hands and feet left out: they are drawn on their bones). A tet joins two bones' flesh only if one hangs from the other and it is at their joint, so an arm lying along the trunk, or two legs, keep apart (a slab is cut between the character's thighs, which its fitted capsules make meet). Each particle is **pinned** to its two nearest joined bones by how deep it is (Position-Based Skinning, Abu Rumman and Fratarcangeli 2015; Projective Skinning, Komaritzan and Botsch 2018): its target is where each bone puts its rest point, blended by weights that fall off as depth^-4. A core particle one bone holds (depth under 0.45, its weight over 0.9) has no mass and sits on its target; out to 0.85 it is pulled there by an XPBD constraint softer the deeper it is (1e-7 to 1e-4); outside that it is free, to jiggle. It starts where its bones put it. Its links are stiffer than a jelly's (2e-4; the free outer layer's 4e-5, the embedded skin's tension), its tets keep their volume (1e-11: a jelly's 1e-9 gave way to a contracting muscle), and it doesn't meet its own bones.
* **Muscles** (`MuscleSpec.limbs`): each side's biceps and triceps (the elbow), deltoid (the arm raised), quadriceps and hamstrings (the knee), and the calf (the ankle, where there is a foot: not on a ragdoll). A muscle is the tets inside its belly, a capsule along its bone to one side of it; each tet's **fibre** runs along the belly, stored as g = Dm^-1 f (its rest edges' inverse times the direction), so that its edges now times g is the fibre now. An XPBD constraint (Romeo et al. 2020) pulls that length toward 1 less its shortening, 40 % of it at full activation in the belly's middle (sin along it), then the tet's volume is put back (in that order: the other way round, each pass's fibre took the volume back out), so the belly shortens and **bulges**. The activation is the angle between two bones' axes between where it starts and where it is full (the elbow's: from 0.35 to 2 radians), worked out from the bones each substep (nothing to replay). Belly particles are held loosely (pinned hard or firmly, the belly couldn't move out), and tets squashed flat at rest get no fibre (theirs was up to 25 times as stiff as their neighbours' and shook the flesh).
* **The skin.** Embedded (`skin=embedded`, the default): the drawn mesh is in the flesh's tets as a soft body's surface is, the character's own (its half-detail level, 24,000 vertices, welded where its pieces meet so its normals are smooth; its head, hands and feet on their bones' bodies), a ragdoll's its flesh's surface (surface nets). Sliding (`skin=sliding`, the character's): a shell of its own, a surface of the flesh's shape 2.5 cm apart (4,064 particles), held together by its triangles' edges and bends across them, each particle held to where it rests in the flesh hard along the normal there (from a point 1 cm under it in the same tet) and softly across, no further than 2 cm (`solveSkin`, after the tets); the mesh rides its nearest triangle, out along its normal. One-way: the flesh never feels it.
* **The écorché** (`body=muscles`, the character's; `MuscleAtlas.swift`): the character drawn as its muscles, red with white tendons, over its bones, like Unreal's Chaos Flesh muscle model ("Emil", which is Unreal's own content, so these are made here). Its skin, the whole mesh (its coarser levels, simplified when the character cache is built, aren't symmetric), becomes a signed distance on a 6 mm grid (`BodySurface`): the Y Bot is made of panels and joint pieces that overlap and leave its elbows hollow, so which side is in comes from flooding the grid from outside around the skin (a gap under about 2.4 cm closes), the distance is to the triangles the flood meets, the rig's bone shapes 8 mm in count as inside within a centimetre of it, and the grid is smoothed. On it 37 muscles a side (`MuscleAtlas.muscles`: the neck's, the shoulders' three deltoid heads, the chest's, the four segments of the rectus abdominis, the back's, the arms' and forearms', the hips' and thighs', the calves' and shins') each run from origin to insertion through marks on the bones (a place along a bone or up the trunk and an angle round it, out to the muscle's depth under the skin), as a tube wider along the skin than into it or a sheet across two to four strands; each is clipped 4 mm under the skin, carved from the layer above, and shares with its own layer's neighbours where they overlap (cut where it is as deep in each), meshed by surface nets at 5 mm (`SurfaceNets`, factored out of `SDFShape.triangles`) without the undersides a fascia, the skin 1.4 cm deeper, hides. Its textures run along each muscle: white at its tendons into the red of its belly and back, with fibre stripes in its colour and its normals. It is one mesh of 195,000 vertices (106,000 of them the muscles', 63,000 the bones') in the flesh as the skin is, so the same muscles bulge it (the left biceps 3.4 mm further out from the arm's axis active than relaxed at the most bent elbow); building it takes 3.1 s at the scene's start. Moving, the scene's frame is 21.5 ms (21.6 before it had bones: theirs ride their bodies rigidly, so they cost only the refit over their vertices) against the skin's 20.1 (the physics pass's soft mesh kernel and the refit over its vertices); paused, 5.3 ms.
* **The skeleton** (the écorché's; `SkeletonAtlas.swift`): 77 bones under the muscles, in place of the character's grey head, hands and feet. The skull (the head's skin 6 mm in, cut above the teeth, its orbits, nose and temples hollowed and its cheekbones and their arches raised), the jaw and two rows of teeth; 24 vertebrae, the sacrum and coccyx; 12 ribs a side and the sternum; and each side's clavicle, scapula, humerus, ulna, radius, hand (the carpals, and a metacarpal and phalanges on each of the character's finger joints), hip bone, femur, patella, tibia, fibula and foot. Each is a few round cones, ellipsoids and thick triangles joined smoothly, placed from the rig's joints and the marks the muscles use, sized to the figure's height, kept 3 mm under the skin and meshed by surface nets at 2 to 4.5 mm. Where a bone is bare in life (the skull, a clavicle, the sternum, the spine's processes, the iliac crest, a kneecap, the shin, the ankles, an elbow's point) it is placed 4 mm under the skin, and the muscles and the fascia, carved from the bones' distance (a 6 mm grid of the nearest one's), leave it showing; the fascia closes off short of the head, the wrists and the ankles. What the fascia hides of the rest isn't drawn (156,000 vertices built, 63,000 drawn). Each bone rides its rig bone's body rigidly (a rib its vertebra's, the kneecap the shin's).
* **A substep**: the bodies and particles move (a kinematic body to its table's pose), then the muscles' activations and the pins, the links, the tets with their fibres, the skin's holds, and the particles' collisions (a barrier between each).
* What it costs (M1 Max, the scene's first 5 s moving at the physics look; `METALRENDERER_BENCH=muscles`). A ragdoll's flesh is 1,793 particles at 3.5 cm, the character's about 2,060; with the character and one ragdoll the scene has 3,852 particles, 12,270 tets in 29 colours, and 22 muscles over 1,893 tets (the default's 3 ragdolls about 7,450 particles):

  | Setting | "physics" pass (GPU) | Whole frame (GPU) |
  |---|---|---|
  | The default (3.5 cm, 3 ragdolls) | 15.6 ms | 19.5 ms |
  | Lattice 5 cm | 6.6 ms | 11.5 ms |
  | Lattice 4 cm | 11.0 ms | 18.5 ms |
  | Lattice 3 cm | 26.2 ms | 30.5 ms |
  | No ragdolls | 5.2 ms | 8.5 ms |
  | 6 ragdolls | 25.1 ms | 29.5 ms |
  | Sliding skin | 21.0 ms | 24.8 ms |

  Stepped on the CPU instead it takes 96 ms a frame on the render thread. Paused, the scene renders in 3.9 ms. As with the jellies, the steps run in one threadgroup; a threadgroup per figure (its flesh is one-way, so it can run from the bones' poses) is the next thing to try.
* **Checked:** `MuscleTests` covers a kinematic body following its table (exactly) and carrying a box on it (to 1 mm over 0.68 m) without letting it sleep; the character's rig (its bones' thicknesses) and its routine (every clip there, no bone jumps but Freeze Var 3's own foot spin, the last step into the first an idle's, within 1.5 m of its spot); the flesh held to its bones (the character's core exactly, a ragdoll's to 0.03 mm, the rest within 2.3 cm, and 5.7 cm on a ragdoll landing); an active fibre shortening to the length asked with its tet's volume within 0.3 %; and on the GPU the first 10 steps against the CPU (within 0.1 mm), two runs and a replay bit-identical, the drawn flesh against the CPU's (to 1.5e-6 m), the left biceps at the step its elbow is bent most in the first 15 s, in the first breakdance freeze (2.8 mm further out active than relaxed, swollen 10.5 %), and the sliding skin after 4 s (on the flesh along its normal, slid 5 mm at most); and the écorché: its 74 muscles each there and under the skin (all by the fat), its sides mirroring to 3.1 mm, its surfaces branching at 0.25 % of their edges (surface nets'), drawn by the GPU as the CPU does (to 7.2e-7 m), its biceps bulging, and its muscles out of its bones (all but 1 vertex); and its skeleton: its 77 bones each whole and 2.8 mm under the skin at least, its sides mirroring to 1.4 mm, and its bare bones (the skull, the jaw, the teeth, the sternum, the clavicles, the kneecaps, the tibias, the ulnas, the hands, the feet, the spine) drawn.
* **Limits:**
  * One-way: muscles never move the bones, and flesh never pushes a body: a ball hits the bones' shapes (the character's fit its mesh, a ragdoll's are 1 cm inside its flesh).
  * Fully active, a belly swells by up to a tenth of its volume (one pass of its fibres and its tets' volumes a substep doesn't settle them); relaxed, it keeps it to 2 %.
  * Where two bones blend (a joint), the pins blend linearly, and lose volume there as linear blend skinning does; the tets give some of it back.
  * The character's bones move as its clips say whatever they meet (its feet don't feel the floor), and only one character's table can be in a scene.
  * The écorché's muscles are sculpted, not anatomy's: their marks are placed by eye on the Y Bot's bones, and its other muscles (the forearm's, the neck's deep ones) are groups. The flesh's few muscles bulge it; the rest move only with the flesh.
  * Its skeleton is stylised the same way: the skull is the mannequin's head 6 mm in (rounder than a skull), the forearm's bones don't cross as it turns, the hand's and foot's bones ride the hand and foot whole (the fingers don't curl), and a bone riding its body can show a gap to the flesh beside it where a joint bends far (the knee, the elbow).
  * The lattice is coarse beside a forearm (3.5 cm across one 9 cm thick): its fibres are few there, and a finer lattice costs as above.

### Liquids

Water, blood and honey, simulated on the GPU as particles (`PhysicsFluid.swift`, `PhysicsFluidGPU.swift`, `Shaders/Fluid.metal`), with the same steps on the CPU as their reference (`PhysicsFluidCPU.swift`), drawn as a surface made again every frame (`FluidSurface.swift`, `Shaders/FluidSurface.metal`) and shaded as a refracting, absorbing liquid (`Shaders/Liquid.metal`). The **Fluids** scene (`METALRENDERER_SCENE=fluids`, `Scene+Fluids.swift`) is a tray of three lanes on the studio floor, one a liquid: each is poured from a pipe above three stone steps at the lane's back, runs down them and fills a basin. Over each basin two boxes are held up and dropped once the liquid is there (a box on the floor as the liquid rose round it couldn't float: nothing gets under it), a light one (250 kg/m³) at 4 s that floats and a heavy one (2000 kg/m³) at 5 s that sinks, slowly in honey; a heavy box on the middle step is in the flow's way, and a wooden paddle lies in front of each lane, to grab with the mouse and stir with. It shares the physics scene's look and `physics`.

The scene list's keys are `liquid=all|water|blood|honey` (one lane alone), `solver=auto|pbf|mpm` (every liquid's; `auto` takes `water=pbf`, `blood=pbf` and `honey=mpm`, each `pbf|mpm`) and `fluid=32768`, the most particles a liquid pours (1024 to 262,144).

* **The liquids** (`LiquidKind`): water (1000 kg/m³, 1 mPa·s), blood (1060 kg/m³, shear-thinning: Carreau's model, 56 mPa·s at rest down to 3.45 when it flows fast) and honey (1420 kg/m³, 10 Pa·s), each with its walls' friction and stickiness, its pour (a 3 to 3.5 cm nozzle at 0.8 to 1.4 m/s) and its look: an index of refraction (1.333, 1.36, 1.49) and an absorption per metre in red, green and blue (water's 2, 0.35, 0.12; blood's 35, 600, 800; honey's 2, 9, 45), so a liquid's colour is how deep it is.
* **Two solvers**, either for any liquid:
  * **PBF** (position-based fluids, Macklin and Müller 2013), particles 1.2 cm apart and a kernel 2.4 cm wide: a substep (one a group, below) predicts where they go, sorts them by cell, lists each one's neighbours (those within 1.1 kernel widths, at most 64, in cell order), then 4 Jacobi iterations of the density constraint (with the artificial pressure that keeps them from clumping, and the walls' and the colliders' share of the density, Akinci et al. 2012, so a particle at a wall isn't short of neighbours), velocities from how far they went, vorticity confinement and XSPH viscosity (honey's strong, with stickiness at the walls). Under rest density a particle pulls its neighbours back a little (5 %), which keeps a thin stream in one piece.
  * **MLS-MPM** (Hu et al. 2018), particles 1 cm apart on a 1 cm grid, 3 substeps a group: particles to grid (with APIC's affine momentum, a Tait pressure from how dense the grid says each is, and the viscous stress, Carreau's for blood), the grid's velocities against the walls, the static colliders and the bodies (nodes inside one count as liquid at rest, so the density stays right beside them), then grid to particles. It holds honey's viscosity, which PBF's XSPH only imitates, and is the default for honey.
* **Integers, so the runs are the same.** The grid's mass and momentum, the impulses on the bodies and the surface's splat are added as fixed-point integers (atomics on floats would add in any order); PBF's neighbours come from a counting sort whose cells keep the order the particles had. Two runs of the GPU are bit-identical, and its first steps match the CPU's to 1e-6 m (after that the flow is chaotic: they part). MPM's particles go to the grid by blocks of 4x4x4 cells (Gao et al. 2018): sorted by block, a threadgroup a block adds its particles' parts in threadgroup memory, then into the grid. With three MPM liquids of 32k particles that halved the "physics" pass (36 ms to 17.5) against every particle adding its 27 nodes' parts to the grid itself (the atomics on a node collided), and the integers are the same.
* **With the bodies, both ways.** The liquid takes a step's 4 contact groups (1/240 s each) one at a time, before each group's narrow phase: it sees the bodies where they are, pushes out of them (and off the walls) and gives each the impulse it took, which the bodies take before their substeps (`fluidApply`: at most 2 m/s a group; it wakes a sleeping body only if that is more than 3 cm/s). Buoyancy and drag are what the pushes add up to. A body held up for a drop waits for it whatever splashes it.
* **The surface**: each particle splats its weight on a grid a particle's spacing apart (trilinear), a [1 4 6 4 1] blur along each axis smooths it, and surface nets put a vertex in each cell the level 0.28 crosses and a quad across each edge it crosses, placed by prefix sums of the cells' counts, so the mesh comes out the same every time (and the same as the CPU's). The mesh has fixed room (a vertex a particle, 32k at least, and twice as many triangles); what it doesn't use is degenerate. Its acceleration structure is built again every frame (`.preferFastBuild`) over as many triangles as it last needed (read back a few frames late) and a fifth more.
* **Shading.** The liquid's instances have a mask of their own, so nothing but the liquid's own rays sees them. In the hybrid renderer a pass ahead of the trace (`liquidKernel`) follows each pixel's camera ray through the liquid: at up to 4 crossings it refracts (Snell, Fresnel exactly, total internal reflection), absorbs along the way (Beer-Lambert) and adds the first surface's reflection (the sky and lights' highlights); the trace then starts from where the ray leaves the liquid, so what is seen through it gets the full G-buffer, direct light, denoisers and upscaler, and a pass after the glass multiplies in what the liquid let through and adds the reflection. The reference path tracer treats it as a dielectric with an inside (a ray in the liquid absorbs as it goes), and its shadow rays pass through it, losing what each crossing reflects and what the liquid absorbs.
* **What it costs** (M1 Max, the scene at the physics look, 1440×900; `METALRENDERER_BENCH=fluids`). The first 5 s pour 14,700 particles of water, 7,700 of blood and 12,000 of honey; from 12 s, the larger caps have filled:

  | Setting (particles: water, blood, honey) | "physics" pass (GPU) | "blas" (the surfaces' structures) | Whole frame (GPU) |
  |---|---|---|---|
  | The first 5 s (14,663, 7,714, 12,025) | 5.9 ms | 4.4 ms | 15.0 ms |
  | From 12 s, 16k a liquid (16,384 each) | 9.6 ms | 5.1 ms | 19.6 ms |
  | From 12 s, 32k (32,768, 27,436, 32,768) | 14.6 ms | 5.3 ms | 23.6 ms |
  | From 12 s, 64k (52,204, 27,436, 42,735) | 17.5 ms | 5.6 ms | 26.5 ms |

  Paused, the scene renders in 4.9 ms: the surfaces and their structures are made again only while the liquids move (and for 4 frames after). Moving, the "physics" pass is the liquids' steps but for the surfaces' meshing (0.5 ms) and the bodies' (0.8 ms). The three liquids' steps run side by side, in a concurrent encoder with a barrier between one step and the next (on the M1 Max a dispatch takes about 20 µs however few particles it has, mostly waiting for the one before: one liquid after another, the 270 a frame took 6 ms; side by side, the first 5 s went from 11.5 ms to 5.9). Stepped on the CPU instead, 2,048 particles a liquid take 207 ms a frame on the render thread.
* **Checked:** `FluidTests` covers the pour (a function of the clock, starting in the stream), PBF water and every MPM liquid staying in its box and settling, Carreau's thinning, and on the GPU: the first steps against the CPU (1e-5 m after one, 1e-4 after three, and after 30 the same centre to 1 cm and spread to 3 mm), two runs bit-identical, a reset starting again, the surface against the CPU's (identical, closed: every edge as often one way as the other), a light box floating in water, blood and honey (PBF) and honey (MPM), a heavy box sinking in water and more slowly in honey, and on the CPU the liquid pushing a box back.
* **Limits:**
  * The liquids don't mix: each has its own lane's box, and stays in it.
  * MPM water and blood are lively: a light box floating on them rocks harder and harder (the liquid's push lags the box's motion), and water splashes higher than its surface has room for; so water and blood default to PBF.
  * No surface tension beyond PBF's pull under rest density: thin streams break into drops, and the surface is blobby at 1.2 cm.
  * Shadow and GI rays pass the liquid by (no caustics, and no shadow under it), refraction is sharp (no rough refraction), and wet surfaces don't darken.
  * A frame takes at most 20 steps: a still at 6 s catches up over its first frames, so the GPU's watchdog never sees seconds of steps in one command buffer.
  * Stepped on the CPU (`physics=cpu`), the liquids aren't drawn: their particles stay on the CPU (it is the GPU's reference, and slow).
  * Metal 4 is untested (the M1 Max has no Metal 4 ray tracing).

### Destruction

Objects that break apart as Unreal's Chaos Destruction breaks them (`Physics+Fracture.swift`, `Destruction/Fracture/`, `Scene+Fracture.swift`, `Shaders/Physics.metal`): fractured ahead of time into pieces, whole until something hits them hard enough, then pieces held together by welds until those break too, with dust and debris where they part. On the GPU, with the same steps on the CPU as their reference. The **Destruction** scene (`METALRENDERER_SCENE=destruction`, `Scene+Destruction.swift`) is a paved courtyard under an afternoon sun: a concrete wall a wrecking ball swings into at 2 s, a brick wall, two concrete pillars with a wooden beam across them, two glass panes in wooden frames, a concrete tower a weight falls on at 6 s, a stone bust, and the gallery's golem as a statue (its mesh cut piece by piece). Cannonballs hit a pane, the brick wall, a pillar and the golem. It keeps its full look (GI and reflections: the glass needs them). Its settings: `pieces` (scales every object's pieces), `toughness`, `strength` (welds), `dust`, `fade`, `loose` (loose joints, below: on by default), `demo` (the wrecking ball, the weight and the shots), `statues`, `massive` (a three-storey building of fractured walls and floors behind the courtyard, over 4,000 bodies, its ground floor's corners blasted by the demo at 2.5 s and 3.5 s, its welds a twentieth as strong so that it comes down: offline), `buildings` (1 to 3 of those buildings side by side, each with its own seeds and corner blasts: over 10,000 bodies with three). In the scene, 1, 2 and 3 pick what a click does: grab a piece (as in the other physics scenes), shoot a ball from the camera, or blast where you point; a box in the view's top-left corner names the tool.

* **Fracturing** (`FractureTree`, `FracturePatterns`, `ConvexCell`): an object is a tree of convex cells, the object's box at its root, each node cut into its children by its material's pattern, up to three levels; a cell is a list of planes, clipped one at a time, its faces' polygons kept for its volume, inertia and neighbours. **Concrete and stone** are Voronoi cells of random sites kept apart (clustered toward a point by `clustering`, Chaos's clustered Voronoi); **wood** is slabs across the grain, then Voronoi cells in a metric squashed along the grain (cells `stretch` times longer: splinters), which are still convex, their bisectors mapped back by the metric; **bricks** are staggered courses, then each brick in halves; **glass** is radial cracks and rings round a point, each wedge cut into shards by tilted chords, then each shard across. A non-convex object (a cylinder, a statue) is cut inside its box and its cells keep only what is inside it (a 7³ sample of its distance: cells with less than 4 % of it inside go). Neighbours that share a face, at any level, and neither holding the other, are welded (Chaos's connection graph), the weld's area the shared faces' part inside the object.
* **Pieces** are SDF shapes: the object's own nodes, then a new primitive, `.cell`, the cell's cut planes intersected (`SDFShapes.swift`; its distance the largest plane's, exact inside and a bound outside; its planes after the nodes in the nodes' buffer, `SDF_CELL` in `Shaders/SDF.metal`), with the interior material on the cut faces (the node's material offset). A box's pieces are their cells, their mass and samples from the polytope exactly; the others' are built from their fields side by side. A model's (`addFracturedModel`, `MeshCutter`): its parts merged into one mesh, each piece its triangles clipped by the cell (normals, texture coordinates and materials kept) with caps on the cuts by marching squares of the model's baked distance grid on each cut face (no loops of cut edges to close: a generated model is rarely watertight), colliding as the grid cut by the cell.
  * **Drawn as meshes** (`Scene.fracturedMeshes`): the pieces collide as their SDF shapes but are drawn as triangles, a box's as its cells' polygons (`ConvexCell.mesh`, a brick 12 triangles), a single cell node's as its box clipped by its planes, any other's as its surface (surface nets, about 4 cm) cut by each cell and capped (`MeshCutter`). An SDF's hit is never committed to the traversal, so a ray marched every piece box it crossed; a triangle's is. The courtyard's frame 14.1 → 10.1 ms of GPU (paused, CPU stepping; the demo 15.4 → 12.0), its pictures the same within 0.6% of pixels. Demolition's office keeps SDF pieces (`addFractured(meshes: false)`): its 10,850 as meshes, whole frames, the solid look 9.4 → 11.3 ms, the full one 13.3 → 12.3, 1.3–1.6 ms more CPU and half a minute more to build. A piece drawn as a mesh still has its SDF shape (it collides as one) but no box structure: `SDFBuffers.buildBoxes` builds those only for the shapes an instance draws, the rest sharing one (with a box each besides, demolition's mesh pieces were 21,700 structures, every encoder binding them all: twice the CPU).
* **Breaking** (`addFracture`, `endFractureStep`): every node of every object is a body from the start (a world's bodies are fixed once it is built); all but the root are disabled (`disabledBit`: in no cell of the broad phase, moved by nothing, drawn shrunk to nothing). A step adds up each piece's **impacts**, the normal impulses (the position pass's and the velocity pass's) of contacts closing faster than 1 m/s, so resting, settling and sliding break nothing. At the step's end a piece whose impacts pass its threshold (its material's toughness times its volume^2/3, and for a piece at least its mass at the material's speed, up to four times that) breaks: it is disabled and its children take its place, moving as it moved, each taking over the impacts by its distance from where they were (the further past the threshold, the further, by its cube root); a child that takes over more than its own threshold comes free (all its welds broken, pushed along the impacts' way at up to 4 m/s), and breaks again the next step if it took more than that. The ground holds the pieces of an object within 25 cm of it (`foundation`): they don't move until something frees them. Both phases read only the step's state and write their own body's, so the GPU's verdict and apply kernels give the CPU's numbers.
* **Shots go through** (`giveWay`, `holdAfterBreak`). A shot meets a held object whole in the step it breaks, and the ground stops it dead; the pieces are only there from the next step. So a projectile (a body that isn't a piece) keeps its speed at the step's start and its hardest hit of the step on a held piece (in its own fracture state, otherwise unused), and if that piece broke or came free, it goes on at that speed, into the pieces. And the pieces of a held piece that broke stay held for 0.25 s, but those its impacts freed (Chaos keeps an anchored cluster's rest in place): the shot's push goes into the ground while the pieces it knocks out get away, then the rest stands on its welds. Let go at once, the welded rest took the push piece to piece, one weld solve a substep, and the wall round the hole toppled after the shot.
* **Welds** are solved as their pair's contact: the narrow phase gives a welded pair one marked contact (lambda.w = 1) instead of its manifold, so welds need no colours of their own (the pairs' colouring has them) and welded pieces don't collide. A weld is a joint fixed in place: its pieces' turn about each other back to rest, then their anchors together, no compliance. It breaks when its load (force over what it holds, plus moment over that times the shared face's radius, as XPBD's lambda / h²) averaged over about a step passes 1 (a substep's alone made tens of kN of a jolt), or when it is pulled 3 mm apart or twisted 0.03 rad (shutting a centimetre in a substep flung pieces at 10 m/s: a piece takes its parent's place where that had moved to). Its anchors are where its shared face is in the world (they were in the object's own space once, as far from the pieces as the object from the origin, so the first small turn after a break snapped every weld of an object away from the origin).
* **Loose joints** (`Physics+LooseJoints.swift`, `LooseJoints`, and the GPU's steps in `Shaders/Physics.metal`; on in both scenes, `loose` and `demloose`). A weld that gives way doesn't let its pieces go at once: it goes **loose** (`info.z` = 2), a link at its anchors that lets them hinge, swing, twist and sag, so a piece goes held → loose → free. Since every neighbour is welded (and in Demolition across objects), what a hit leaves hanging hangs in chains and nets, and a collapse sags before it gives way. The rules:
  * Only a weld that gives way under a load goes loose (a slab bending, a ledge hanging). One that gives way while either piece is **shaken** by an impact (struck this step, by a contact, a blast, a shot or its parent's break, or in the 0.5 s since: `struck`, `hold.y`) breaks, as do all of a piece's welds when its impacts free it (`breakWelds`): debris still flies from a hit.
  * The link has **play**: 10 cm, plus what hinging opens (pieces that turn about the edge where they press together open the middle of their shared face by the chord, 2 × half the face's narrowest width × sin(turn / 2): `loose.w`, from the polygon when the tree is cut, `ConvexCell.polygonWidth`). Past the play it is a spring whose stiffness its strength gives (it pulls with all it holds 3 cm further: XPBD with compliance `give / holds`), with a lighter piece's share of the pull capped at 10× the heavier's. The turn is free up to 1.7 rad from where they were welded, then a spring the same way (all its moment 0.2 rad further).
  * It lets go when its load (as a weld's, averaged over about a step) passes 1, when it is stretched 10 cm past its play, when it has carried over a quarter of its strength long enough (fatigue: 1.5 load-seconds), or when its time is up: 3 s, give or take half, its own by a hash of its pieces, counted asleep or not, and its pieces are woken. A link to a piece that broke into its children goes too.
  * Two pieces a link holds press on each other where they hinge: their contacts are no impacts (`linked`), else a swinging ledge's bricks knocked each other free in the air.
  * Not in the contact colouring as a holding weld is: a pair is found by its pieces' boxes, and a held piece's partner that swung away from it lost its pair, so its link was never solved or let go again. The step's loose links are gathered at its start (`gatherLooseLinks`) into colours of their own (`colourLooseLinks`: in weld order, each the lowest of 64 colours neither of its pieces has a link in yet, a bit per colour in each piece's mask; those no colour takes after them), and solved a colour after another after the contacts' colours each substep, then damped (3/s, as a joint) after the kicks. The GPU does the same in the same order: `physicsLooseGatherKernel` (one threadgroup after the commands: the welds aged and let go in runs, the rest gathered in weld order, then coloured by one thread), and `physSolveLinks` at the end of the substeps' kernel and of `physicsWideTailKernel` (a colour's links on every thread; they share no piece). It tracks the CPU as its welds do (`testTheGPULinksAsTheCPUDoes`: 0.6 mm apart at 0.2 s, as without links; then welds at their strength go loose a step apart, and the swings part).

  What it took (`LooseJointTests`, and the probe `LOOSE_PROBE=1`, which prints both scenes' welds holding, loose and broken, why the links let go, and what still stands, each second, with and without): a pull that fought the hinging contacts snapped every link in a fraction of a second (hence the play the turn opens); a rigid stop at a 0.6 rad bend took a swinging ledge's whole momentum in a substep (hence springs, and a bend past a right angle: a link holds less than the weld did, so a ledge can't be held out, it swings down and hangs); with 2 cm of play, with links that only aged while their pieces moved, and with links for welds snapped by a jolt, the massive building's cracked ground floor settled onto its links as tied masonry, slept, and never came down. Now a ledge of bricks whose welds can't hold it swings down and hangs (every brick linked at 1.5 s, where without links 9 of 10 are on the floor), and comes down when its links' time is up; the massive building tips over as cracked slabs held together at 8 s (without: a heap) with about 250 links alive, and is down by 9 s (8 s without); the demolition demo has 400 to 460 links hanging from 7 s, chunks leaning at its blown corners.

  What it costs (M4 Max, release, the CPU's step, loose joints off → on): `demolitioncpu` falling 4.48 → 6.85 ms, `destructioncpu` massive moving 3.09 → 3.23 and settling 4.11 → 5.24; the GPU's frame +0 to 0.27 ms. A time profile of the demolition run puts the links' own work (gathering, solving, damping) at 3.4 % of the physics, about 0.2 ms; the rest is more physics, pieces that hang on in contact and moving instead of lying still asleep (the narrow phase's samples up by half). On the GPU's steps (`destructioncpu`'s massive gpu rows, against the commit before): moving 8.78 → 9.41 ms a frame; settling 8.06 → 12.30, but that is the collapse a few seconds later (from 10 s, without links 1,022 of 1,653 pieces sleep, with links 8 of 1,858: they have only just come down; at 18 s both take 9.6 ms a step). The links' own part is nothing before any weld goes loose (the gather skips its scan of the welds while no link is alive or new: `PHYS_LINK_NEW`), and 0.1 to 0.4 ms a step with about 80 alive.
* **Heaps.** Rubble is thousands of flat convex pieces lying on each other, and three things kept it from ever coming to rest (it rocked, crept flat across the courtyard and never slept):
  * The narrow phase's walk for the deepest point between two flat shapes (an edge across an edge) isn't taken between pieces: on a cell's distance, whose gradient jumps at every edge, it ended somewhere new each step with a normal off the patch's, which tipped the pair's normal. Their corners and edge midpoints are enough.
  * With fractured objects a body's 16 partners are those whose boxes (each shape's in its body's space, from its samples: `shapeBoxes`) overlap, nearest by the gap between the boxes (`physicsFracturePairsKernel`): a flat piece's bounding sphere is far bigger than it is, and in a heap more spheres overlap than a body keeps.
  * A pair only one of its bodies lists (the other's list is full: a slab under a heap touches more than 16 pieces) is kept by that one (`physicsFractureLinkKernel`, pad = `oneSided`): without it the piece sank into the slab and was pushed back out. What the colouring leaves, these most of all, thread 0 colours once a step, in entry order, into up to 32 more colours after the rest (each body in each at most once), each solved in parallel; only what is left after those goes one pair after another (`physColourPairs`).

  `DestructionTests.testTheBuildingSettles` (`DESTRUCTION_SETTLE=1`) prints the building's heap every half second: it is down by 8 s, and from 8 s to 20 s it keeps its reach (7.5 m) and its height (1.0 to 0.93 m); before the heap fixes, it spread on and stirred at 0.18 m/s. A heap that is still but not yet asleep is the solver's last few mm/s, under the sleep test's turn.
* **Heaps that sleep** (`PhysicsCPU.settle`, `wake`, `idle`; the same on the GPU). The pieces of a settled heap creep at around a cm and 2 degrees a second on the solver's last corrections, and about 44 of the massive building's rock past the wake speed each step, in place. So with the old tests they never stayed asleep: at 17 s, 761 of its 2,300 pieces woke over 2 s and 771 slept. Now, in a world with fractured objects:
  * Rubble is a piece more than 0.5 m from where it began (`fallen`), welded or not. A structure still standing, or sagging on its way down, sleeps and wakes by each step's speed, as before: a collapse starts slowly, and rules that let it sleep while it sagged held the building up for a second.
  * Rubble is still while it stays near where its still time began: moved less than the sleep speed × the sleep time (2.5 cm), and turned its mass less than the sleep turn × the sleep time. Its timer no longer restarts on each step's jitter.
  * What wakes a sleeper is how far a partner went over the last step (`stepMotion`), not its velocity after the last substep. Rubble wakes only for a hit (a partner going 10× the wake speed, 1 m/s), a partner moving on (it left its still place within a quarter second of arriving there), or a partner under it (its centre lower) leaving its still place at all. A piece just woken starts its time there, so it wakes nothing. Without the last rule, what rested on a piece that slid off slowly stayed where it was: a loose heap shot, blasted or pulled at, let sleep again and then woken all at once, moved up to 9 cm in a second (`testASleepingHeapWakesWhereItIsTouched`, now 0.8 cm at most, before the heaps slept 1.4 cm).
  * A pair neither of whose bodies moves, other than a weld, takes no colour and isn't solved (`idle`, pad = `idlePair`, which the colouring's rounds pass by). Left uncoloured but in the rounds, they kept their neighbours from ever winning, and the building's welds, solved last as leftovers, held it up.
  * On the GPU, those pairs find no contacts (`physicsFractureNarrowKernel`), and the pairs the colouring leaves are solved from a list. Thread 0 had scanned all 170,000 entries for them, twice a substep: a second a step.

  Three buildings at 25 s on the CPU: 632 pieces awake (before: 4,457), a step 20 ms (66 ms); settling in `METALRENDERER_BENCH=destructioncpu` (from 10 s), the CPU's frame thread 78.8 → 31.0 ms. On the GPU (`testTheBuildingSettles`), 88 % of the heap is asleep from 14 s on (before: about 50 %), and its height holds at 0.94 m. Scenes without fractured objects step as before, bit for bit (CPU digests, GPU states).
* **Big worlds on the GPU** (with fractured objects; `PhysicsGPU.wide`, `wideSteps`). The step had been a few kernels around one threadgroup, one GPU core, that coloured the pairs and ran every substep; three buildings settling took 66 ms, timed part by part: the broad phase 16 ms, the colouring 12 ms, the substeps 22 ms, the narrow phase 10.
  * The broad phase's grid has levels, as the CPU's (`physicsFractureInsertKernel`, `physPairs` with `levels`): 16 → 3 ms, the same pairs.
  * The colouring's rounds are dispatches over the live pairs (`physicsColour*Kernel`, two a round, indirect: the GPU knows how many there are), the same colours: 12 → about 2 ms.
  * The substeps' stages are dispatches over every body and each colour (`physicsWide*Kernel`), with nothing but bodies and joints. A dispatch costs a few µs however small, so only the big colours, the rounds' first 10 and the left-over pairs' first 4 (the colouring hands its lowest out first: in a settled heap 400 to 3,000 pairs each, the rest 1 to 200), are; the rest, and the pairs no colour took, run in one threadgroup (`physicsWideTailKernel`). All 64 colours as dispatches made the collapse 45 % slower than one core.

  Three buildings (`METALRENDERER_BENCH=destructioncpu`), the GPU's physics pass: settling 46.7 → 29.8 ms, collapsing 15.6 → 16.7 ms. The colouring and the grid give the same numbers as before (the GPU states in the scenes equal main's); the substeps' dispatches round a last bit differently from the one threadgroup (the same functions in other kernels), so a fractured world's GPU steps are no longer main's bit for bit, as they never were the CPU's.

  Where the GPU's settling step goes now, three buildings at 12 s (6,156 live pieces, 4,127 asleep), each part timed alone in turn on a real step: the broad phase 4.1 ms, the first narrow phase 2.1, each contact refresh 1.6 (three), the colouring 1.8, each run of 4 substeps 3.8 to 4.6. A run of 4 substeps is about 140 dispatches, one after another: each colour's must see the last one's bodies. They cost about 20 µs each, but most of that is the colour's own work, the chain of reads and writes of one pair, not the dispatch. What was tried, and dropped:
  * **The runs in one dispatch** (a few threadgroups that wait for each other between stages, on a device-wide barrier: an atomic count, spun on with a read-modify-write, since a plain atomic load read a core's stale copy for ever; Metal 3.2's device-scope fences; 2 µs a barrier). A run took 4.5 ms against 2.1 by dispatches on the same state: the fences send every read after a barrier past the core's cache. And the data a threadgroup reads of another's writes was only right with `coherent(device)` buffers past 8 threadgroups.
  * **Everything in the one threadgroup** (`physicsWideTailKernel` for every colour): 5.1 ms.
  * **More colours as dispatches**: 14 and 8 (against 10 and 4) made the settling heap's run 2.25 → 1.9 ms, but the courtyard's and the massive building's steps slower (empty colours still cost a dispatch). An indirect command buffer the GPU writes with only the colours there are would remove those.

  So the GPU's steps of a settling heap are about a thousand colours one after another, each a few µs at best, and the CPU's are as fast: on the M1 Max (`destructioncpu`) the CPU's step and the GPU's physics pass were 2.0 and 4.7 ms for the courtyard, 13 and 16 ms for the massive building settling, 31 and 30 ms for three buildings settling. The CPU's run beside the frame; the GPU's are the frame's (in the window, the massive building settling drew at 16 to 23 fps with the GPU's steps and 120 with the CPU's). Automatic steps worlds with fractured objects on the CPU (`PhysicsSettings.runsOnGPU`); the GPU's stay a choice ("Physics on").

* **Faster GPU steps, its own solver** (with the substeps across the GPU: `PhysicsGPU.jacobi`; `METALRENDERER_PHYSICS_JACOBI=0` for the colours one after another, as before). The GPU's steps no longer follow the CPU's: its heaps settle as well (all of a loose heap asleep by 8 s; the massive building's 86 % asleep at 20 s, 87 % before, at the same height), but a building comes down at another time, and a step is no longer the CPU's to the last bit. A replay is still the same, bit for bit (`testTheGPUsReplayIsTheSame`). `METALRENDERER_PHYSICS_PARTS=1` times the step's parts apart in a benchmark (`phys broad`, `phys narrow`, `phys colour`, `phys substeps`, `phys fracture`: `PhysicsGPU.parts`).
  * **The kicks by Jacobi** (`physicsJacobiKickKernel`, `physicsJacobiApplyKernel`): each pair's kicks on its own copies of both bodies, from the velocities the substep left, into its entry's slot; then each body takes them, summed in entry order (per body the step's pairs it is in, sorted: `physicsTouch*Kernel`). Not 14 colours one after another and the tail, but 2 dispatches. A plain mean (a k-th of each) left a support's kick, which stops what the push left of a contact's speed apart, a k-th of what it should be: the heaps bounced and the massive building blew apart (60,000 J in its fall where the colours had 2,600). Each kick counts as |d|² / max(d · S, |d|²), with d the kick (velocity, and spin at the body's radius) and S their sum: kicks that agree count once, kicks across each other each count whole, kicks against each other cancel. A mean by size still left loose heaps awake (94 %); every kick against every other, O(k²), cost more than it saved. Impacts' strikes are taken by the same shares.
  * **The tail's pushes by Jacobi** (`physicsJacobiPushKernel`): the pushes stay a colour at a time for the first 10 colours (they hold the heaps up), and the colours past them and the leftovers, which one threadgroup took one after another (a heap's hubs, a slab a few dozen pieces touch, made 20 to 30 colours of a few pairs each: 3.75 ms of three buildings' 8 ms of substeps), are one dispatch and the same shares (how far each pair moved and turned each body). The welds in them solve on their own copies too; the loose links stay a colour at a time, their threadgroup dispatched only when the step has links.
  * **The colouring's rounds greedy** (`physicsColourPickKernel`, `...CommitKernel`): each uncoloured pair, the one-sided too, takes the lowest colour neither body has and claims both with (colour, entry); it keeps it if it holds both. 48 rounds, not 64 × 2, no extra colours (what is left is the tail's). (With the colours one after another the old rounds stay: in among the colours, the one-sided pairs left a loose heap awake, 179 of 196.)
  * **The narrow phase over the owned entries** (`physicsNarrowListKernel`): the step's first, not a SIMD group for each of 16 entries a body; the refreshes over the colours' pairs.
  * **Quiet bodies keep their partners** (`physicsPairsKeepKernel`): asleep or held, while no body that moves reaches any cell of a coarse grid its reach covers (a bit a cell: `hotBuckets`) and its partners are all quiet. Only the rest look (a list, an indirect dispatch). In the benchmark's settling (10 to 14 s) most of the heap is still awake, so it saves less there than it will later.
  * **A SIMD group a body that looks** (`physicsFracturePairsKernel`): its 32 lanes split the levels' cells, the big bodies and the statics, each keeps its nearest 16, and the group takes the nearest 16 of all of theirs (`simd_min` on the gap, then on the body: a body two lanes met through one bucket is taken once). The same partners, bit for bit, as one thread a body found; that one waited on the slowest body, a slab under a heap or a big body that looks at every body. Three buildings settling: the pairs 2.24 → 0.67 ms, the physics pass 7.92 → 6.39 (massive settling 6.34 → 4.91; median of 3 alternating rounds against main).

  M4 Max, release, `METALRENDERER_BENCH=destructioncpu METALRENDERER_BENCH_ONLY=gpu`, the physics pass (median of 3 alternating rounds against main): courtyard 2.00 → 1.40 ms, massive moving 6.87 → 4.77, massive settling 9.21 → 6.41, three buildings moving 8.60 → 5.99, three buildings settling 13.54 → 8.04 (the GPU frame 16.86 → 11.41). Automatic stays on the CPU for fractured worlds: its steps run behind the frame. What didn't help: the box test's early out (the gap past a separating axis), and a finer hot grid (a big body's reach then marked too many cells, and no one kept theirs).

* **Commands** (`FractureCommand`: shoot, blast, wake, release) are kept with the step they start at and done by the step's first kernel, so a replay does them again and any time's state is the same however it was reached (the scripted demo is a list of them). A shot launches one of a pool of disabled balls from the camera; a blast pushes what is round it out and up (a held piece takes only the impact).
* **Dust and debris**: each step's breaks go into a ring of 64 steps on the GPU (`physicsFractureEventsKernel`, in body order: the same every run), and before each particle step `particleInjectKernel` makes them events of a proxy emitter per material, whose children are a puff of smoke-atlas dust (none for glass) and mesh chunks of the inside that bounce off the scene (Particles.swift). In a replay the physics and the particles both take 20 steps a frame, so they keep pace. The CPU's steps log their breaks the same way (`PhysicsWorld.breakLog`, `breakSteps`: the latest 1,024, each with its step), and the renderer writes each into its step's slot of a ring of its own before the frame's particle steps (`Renderer.writeCPUBreaks`); behind the frame, a step the stepper finished after its particle step was taken goes into the frame's first: its dust comes a frame late.
* **Fading**: a small leaf (under 10 cm, 6 cm for a statue's) lying still for 6 s shrinks away over 1.5 s and is disabled (`fade`).
* **The Fracture Editor** (Shift-F, or Shift-Cmd-F; `Destruction/Fracture/Editor/`): the scene's objects, each one's recipe (material, pattern, seed, pieces at each level, toughness, weld strength, clustering, jitter, and the pattern's own grain, brick size or crack centre), a preview of its pieces at a level held apart (`DestructionSettings.preview`), and what it is made of. An edit builds the scene again with it (`DestructionSettings.recipes`); Save writes the recipes to `Assets/Fracture/recipes.json` (`FractureStore`; `METALRENDERER_FRACTURE=builtin` leaves them out).
* What it costs (M1 Max, `METALRENDERER_BENCH=destruction`: the first 10 s moving; `destructionmassive` at the physics look). The courtyard is 917 bodies (about 700 enabled at most):

  | Setting | "physics" pass (GPU) | Whole frame (GPU) |
  |---|---|---|
  | Pieces 1x | 1.8 ms | 12.0 ms |
  | Pieces 2x | 2.2 ms | 12.4 ms |
  | Massive (4,190 bodies, physics look) | 8.8 ms | 15.1 ms (p95 26 ms) |

  Paused, the scene renders in 9 to 13 ms (more as dust and pieces fill it). Building it takes a few seconds (the golem's cut and its pieces' mass properties most of it).
* **Checked:** `DestructionTests` covers the cells filling each node exactly (every material's pattern), the same seed making the same pieces, an anchored wall standing, a shot breaking a wall where it hits, knocking pieces out and the rest standing (the scene's brick wall and its cannonball too: bricks knocked out, under 30 % of the wall moved, nothing flung over 6 m), a loose heap of 196 shards four deep asleep in 8 s on both the CPU and the GPU and still a heap, a blast breaking a wall and a replay doing the same to the bit, small pieces fading, and on the GPU the same pieces breaking as on the CPU through a shot's break (within 3 cm after 16 steps: a weld at its strength breaks on one and holds on the other; 20 steps later, as the shot goes on, a piece at its threshold can break a step apart on the two), and the scene's census along its demo (`DESTRUCTION_SCENE=1`). Scenes without fractures step and draw bit for bit as before (the fracture paths are kernels and functions of their own: a branch inside the old ones changed the GPU's rounding).
* **Limits:**
  * Pieces are made ahead of time: glass cracks round its pattern's point, not where it is hit, and a piece never breaks into anything its tree hasn't.
  * A piece of a non-convex object cut by a convex cell can be two parts that move as one.
  * Separate objects aren't welded to each other: a beam rests on its pillars, a building's storeys on their floors.
  * Welds hold rigidly (no bending before they break: then they go loose, on the CPU only), and a body keeps 16 partners: a pair neither of two crowded pieces lists is dropped (rare, after the boxes and the one-sided pairs).
  * A shot that breaks a held piece goes on at its whole speed (breaking takes nothing from it), and only its hardest hit of a step counts. What it does next is sensitive to the start: the brick wall loses 14 to 22 of its 103 pieces depending on the last bit of a float.
  * The rest of a broken held piece is held for a fixed 0.25 s, whatever hit it: a slow, heavy push that lasts longer (a wrecking ball leaning on a wall) goes into the welds after that.
  * Dust comes from where a piece broke, not along the crack.
  * The golem's sign is the baked grid's three-axis vote: a model with shells inside shells can get caps where it is hollow.
  * Metal 4 and the M4 Max are untested.

### Demolition

A generated office to wreck (`METALRENDERER_SCENE=demolition`, `Scene+Demolition.swift`, `DemolitionBlueprint.swift`, `Physics+Demolition.swift`, `Renderer+Demolition.swift`). Fly round it or walk through it, and break it with a machine gun, rockets and TNT. It opens in solid shading (its own look, below), and its physics always runs on the CPU, behind the frame.

* **The office** is the building generator's (`BuildingGenerator`, the office style made plainer: one block, no shops or podium, windows in bays). Its plan and openings are cut into about 760 blocks at 5 storeys. Each block is fractured as the destruction scene's objects are, about 10,850 bodies in all:
  * outer walls as piers and spandrels, with glass in the windows (windows and doorways go up to the slab, so there are no lintels: a light block between heavy ones is what an awake stack fails to hold);
  * each storey's slab in panels of at most 4 m, cut round the stair well and the lift shaft;
  * columns where the panels meet in open rooms;
  * partitions between rooms;
  * the stair as thin sloped flights, landings and a spine (a walker climbs a slope where it would trip on a step);
  * the furniture as one box each (`Interior.furniture`, which the interior builder now keeps).

  No two blocks start inside each other (a millimetre apart), and each stands on something (`DemolitionBlueprintTests`).
* **Welded across objects** (`Scene.weldNeighbours`, `PhysicsWorld.addWeld`). Every structural block is welded to the blocks it touches, at every level of both fracture trees, as Chaos's connection graph is. The office is one structure: a broken panel's edge pieces stay held to the panel beside it, and the slab is a plate, not panels each on its own. Before this, interior panels dropped where a column was missing, thin partitions and panes toppled, and the whole office came down when woken.
  * Everything starts asleep. A pair of welded bodies neither of which moves takes no colour in the demolition world (`idleWelds`, a flag the other scenes leave off, so their numbers are unchanged). Standing, a step and a frame went from 6.5 to 4.6 ms of CPU.
* **Tools** (keys 1 to 4), aimed with the crosshair while the mouse is captured:

  | Tool | What it does |
  |---|---|
  | Machine gun | 12 bullets a second. A bullet breaks the piece it hits a level (3× what breaks it); a smallest piece is knocked out at once and away at 3.5 m/s |
  | Rocket launcher | One of 8 balls, sent at 28 m/s with its drop allowed for. It goes off where it would meet something in the step, or on the ground, or when a hit slows it, or after 4 s: a 2.5 m blast over 6 steps, and a fireball |
  | TNT | A charge stuck where you aim (up to 16, carried by their piece, moved onto the nearest of its pieces when that breaks). The right button sets them all off: 1.8 m blasts |
  | Grab | As in the other physics scenes, with the cursor free |

  They are commands (`hit`, `rocket`; a blast for TNT), sent with the next frame's steps (`Scene.physicsCommand`), so a click never waits for the steps running, and kept with their step, so a replay does them again.
* **The walker** (Shift-V walks or flies; W A S D, Shift runs, Space jumps, Return goes back to where you last stood) is a capsule body that doesn't turn (`walkerBit`). Each step its speed over what it stands on (rays down from its middle and round it) is brought toward the input, so it walks up the flights, rides what falls under it, falls through holes and is pushed by debris. Its contacts break nothing. If it falls out of the world or is buried, it is put back where it last stood. The camera is its eyes, eased over 30 ms.
* **The mouse** (`RenderView.captured`, `RendererController.setCaptured`). The first click in the view captures it: the cursor is hidden and held in the middle, and its moves turn the camera. Esc, the Grab tool, another scene, or leaving the window or the app lets it go. The HUD (`DemolitionHUD.swift`: crosshair, tools, charges, keys) is a view over the render, never in frames. R restarts: the player's commands are dropped and time goes back to 0.
* **Settings:** `demfloors` (4 to 6), `demseed`, `demwidth`, `demdepth`, `dempieces`, `demtough`, `demstrength`, `demfurniture`, `demglass`, `demdust`, `demfade`, `demloose` (loose joints, as the destruction scene's), `demdemo` (a scripted rocket, TNT, a burst and the walker into a hole: the benchmark's).
* **What it costs** (M1 Max, release, `METALRENDERER_BENCH=demolitioncpu`, solid look at 1920×1200):

  | | Physics in the frame: `cpu` | Behind it: frame thread | GPU |
  |---|---|---|---|
  | Standing (asleep) | 4.6 ms | 4.0 ms | 7.8 ms |
  | Corners blown, falling | 9.1 ms | 4.3 ms | 12.1 ms |

* **Checked** (`DemolitionTests`):
  * it stands when everything is woken at once (a few cm of settling; a few light pieces jolt);
  * a blast stays where it is;
  * a burst knocks pieces out of a pier;
  * a rocket goes off within 0.2 m of where it was aimed;
  * the walker climbs a flight to its landing, and falls through a hole TNT blew;
  * a replay with the player's commands is the same to the bit;
  * one thread and all agree (`PhysicsThreadsTests`).
* **Limits:**
  * The office is sturdy: corner TNT takes the corners, not the building. Weld strength (`demstrength`) is the lever.
  * The window's capture, HUD and play are untested by hand.
  * The new commands are the CPU's alone.

### Cars

Node-beam cars to drive and crash, BeamNG's way (`METALRENDERER_SCENE=cars`, `Sources/Physics/Cars/`, `Scene+Cars.swift`, `Scene+CarGround.swift`, `CarPlayer.swift`). A car's body is a frame of nodes and beams that bends where it is hit and keeps the dent; it rides on four rigid wheels, turned by an engine through a clutch, a gearbox and differentials. Its physics runs on the CPU, behind the frame, or with the Physics on setting at GPU on the GPU, beside it ("On the GPU" below).

* **The body** (`CarBlueprint`, from a `CarSpec`: the Civic Type R, the Karoq, the Panamera and the Santa Fe, sized from their models). Cross-sections ("stations") every 34 cm from bumper to bumper, each a ring of ten nodes on the body's profile (sills, belt line, the top's edges and middle, the floor inside the wheels), triangulated by chords. Beams join each station to the next, two diagonals across each panel, and beams to the station after next for bending. The cabin's beams are stronger than the crumple zones' in front of the windshield and behind the rear window, the floor's rails stronger still. About 230 to 300 nodes and 1,200 to 1,650 beams a car, its parts included.
  * The engine is eight nodes on mounts, held from the sides: on the floor's middle, a flat sheet, it sagged the front 6 cm.
  * Each wheel hangs from a knuckle of five nodes on a double wishbone, its kingpin 4 to 6 cm inboard of the wheel's middle. The wishbones and tie rods bend past 40 kN (the wheel toes out: the car pulls) and break past 90 kN. As stiff as a rigid beam, their load is their constraint's force over the substep (lambda / h², after the corners' passes), not their stretch: a millimetre the solver leaves would read as 50 kN, and they bent as the car stood.
  * **Toe under power.** The drive's pull moves a knuckle forward on its mounts a little. With the steering arm behind the axle the knuckle turned about the arm's end, and a front-wheel-drive car's wheels toed out 2.7° under full throttle: the car wandered off line and a heavy one spun. Now the arm is ahead of the axle (front steer), straight ahead of the kingpin and square to its tie rod (10 cm further in, 54° from the rod's line, a wheel steered to full lock one way and then the other went over centre and stayed sideways), a rear knuckle has a second toe link behind it, and the corners' beams are solved twice more a substep while they are well short of their yield (a crash's loads are left to bend them as before). The toe under power is 0.1 to 0.3°, and every style runs straight. A self-aligning torque in the tyre was tried: about 10 N m against the pull's 450, it changed nothing. The mounts are a subframe tied to the sides. A spring with its damper is preloaded for the corner's share of the weight (from where the mass is), with a bump stop and a rebound strap. The front tie rods are the steering: their length is the steering wheel.
* **Beams** (`CarBeams.swift`) are XPBD distance constraints with damping, solved one after another in a fixed order, each beam next to its mirror. An order that alternated each substep made a two-substep rhythm that grew until the nodes flew apart, and the left side going first pulled a launching car to one side. A beam's load is the force its stretch stands for (`(length − rest) / compliance`, never lambda / h², which a substep's jolt makes huge), averaged over a few substeps. Past its yield, its rest length flows and its yield hardens: the dent stays. Its load summed over a step breaks it past its strength.
* **Wheels** are rigid bodies (`wheelBit`, a rim without friction) held at two points of their axle to the knuckle's hub nodes, free to spin. A wheel comes off (a body of its own, its friction back, met by the cars' nodes) when three of its knuckle's links break, or when its axle takes a knock along the ground harder than 32 kN in a substep: a 60 km/h curb knocks 39 kN, a speed bump at 60 km/h 23 kN (a bump mostly lifts; averaged over a step, the two were alike).
  * **The tyre** (`CarTires.swift`) is no collision shape. It is a radial spring and damper toward the nearest static under the wheel, and a contact patch whose slip gives the force along and across the road by a combined-slip Magic Formula, blended into Coulomb friction below 3 m/s.
  * Its impulse is never more than stops the slip of the wheel and its hubs. Sized for the car's share of the weight, it flung the 20 kg wheel past its slip and the slip across flipped every substep, using up the grip.
* **The drivetrain** (`CarDrivetrain.swift`): an engine on its torque curve with an idle control and a limiter, a clutch that slips at a launch, an automatic or manual gearbox, open or limited-slip differentials, brakes, a handbrake.
  * Traction control and ABS are on by default: the throttle eased off and a spinning driven wheel braked, from the tyre's peak slip; a locking wheel's brake let off. With an open differential and no brakes on a spinning wheel, a launch turned the car toward the wheel that gripped.
  * What turns the wheels turns the engine's nodes back; what brakes them turns the knuckle.
* **Drawing between steps.** The steps come 60 times a second, the window's frames faster: drawn from the latest step, a car moved on some frames and not on others and the chase camera stuttered. A car scene's stepper keeps its last four steps, and each frame draws the two round its time blended (`PhysicsStepper.Drawn.between`: nodes, bodies, the cars' frames), a time that moves on by each frame's length, eased toward half a step behind the latest steps (`Scene.drawnBetween`). The chase camera is placed after the scene has moved (`SceneBehaviour.lateUpdate`): from `update`, before it, it chased where the car was a frame ago, and every frame of another length showed the car somewhere else on the screen. It looks at the body's middle (`CarTelemetry.centre`). With frames of 12 to 20 ms, a car's speed from frame to frame changes by 50% drawn from the latest step, by 2% drawn between them (`testFramesBetweenStepsAreSmooth`). Benchmarks step in the frame and draw the steps as they are.
* **Input** is a `car` command (the fracture commands' list, stamped with its step), kept until the next, so a replay drives the same: W/S throttle and brake (reverse from a stop), A/D steer, Space the handbrake, Q/E shift and M manual or automatic, R restart. The camera chases the car; with the mouse captured, it turns round it.
* **Cameras, slow motion** (phase 4, `CarCameras.swift`, `CarDirector.swift`):
  * **C** goes round the cameras: the chase, the hood (over the front axle), the cockpit (the driver's eye: `CarPack.Entry.eye`, from each model's seat and steering wheel, `Tools/cars/inspect.py`), an orbit round the car, and trackside (a post 14 m ahead and 5 m aside that pans with the car, moved on once it is 30 m off or past). Each is placed from the car's frame as the frame draws it; a switch is a cut (`Renderer.cut`: no history for the denoisers, TAA or MetalFX).
  * **T** slows time: 1×, ½, ¼, 1/10 (`SceneBehaviour.timeScale`, on top of the Time scale setting and gone with the scene). The steps come less often and each frame draws the two round its time blended, so slow motion is smooth.
  * **The crash demos are directed** (`cardemo` `wall`, `headon`, `breakables`, `props`; until a key is pressed, R directs them again): the run-up behind the car in real time; the hit, from the car's speed falling 2.5 m/s within 0.1 s or 25 beams bending; from there 1.2 s of the crash at 0.3×; then real time again. `video.sh -m carsvideo` films the four (`.claude/skills/offscreen`); `-m carscams` shows each camera and each model's cockpit. Benchmarks press keys with `.at(time, .key("c"))` (from a setting's second frame).
  * **Limits:** the cameras have no roll; the orbit and trackside cameras can go through a wall. There is no replay: time only runs forward (R starts the scene again).
* **Drawing.** Each car's panels (`CarSurface`: its model's paint and lamps, its glass). Each vertex is embedded in the node hull's triangles, and in those its neighbours follow, averaged: `GPUSoftEmbed.triangleKind`, drawn by the soft bodies' kernel (`physicsSoftMeshKernel`) and refitted every frame. A triangle is on the part over the body's hull triangle nearest it (a vertex two parts share is split), so a door's panels go with the door.
* **What a car meets** (phase 3):
  * **Other cars** (`CarContacts.swift`): each substep, each car that meets another hashes its hull triangles (its body's and its parts'), and each node of the other is pushed out of the triangle it is deepest in, the push shared by mass so what one car loses the other takes, held by friction. A part that came off meets its own car the same way. Pairs run a colour at a time (no car twice in a colour), in a fixed order: one core and all of them give the same steps to the bit, for every car (`testContactsAreDeterministic`). A car's nodes and tyres also meet the other cars' wheels, as each stage began (`CarSystem.wheelBodies`): each car's thread moves its own, and read live they made the steps depend on the cores.
  * **Bodies** (props, wheels off, pieces): a node's push on a body is shared among the pushes on it the substep before (mass splitting, summed in the cars' order), so twenty nodes against a crate don't shove it twenty times as far, nor stop the car as one would.
  * **Breakables** (fractured objects): a node's knock on a piece (faster than 1 m/s into it) is its strain, as a shot's is. A car that breaks or frees what it hit gets back what it lost that step against it, less what breaking it took (`carsGiveWay`, the shots' give-way): against held pieces it crumpled as against a wall, and a brick wall at 50 km/h stopped it standing. It now goes through, the bricks scattered.
  * **Tyres on bodies:** a tyre stands on the nearest static or body under it, the body's surface moving under it, and pushes it back (`tyreKick`). Traction control and ABS compare each wheel's spin with its speed over what it stands on (`CarWheel.over`): over the world's, a car pulling away off a platform sliding back read as wheelspin and lost its throttle.
  * `-m carscrash`: two cars head on at 50 km/h each, the Civic through the brick wall at 50 and into the crates at 40, each before, as and after it hits. `cardemo` `headOn`, `breakables`, `props`.
* **Breaking** (`CarDamage.swift`, at each step's end, each car on a core of its own):
  * **Parts** (`CarBlueprint.Part`): the bumpers (an end below the belt line, on six clips), the hood and the trunk lid (two hinges, a latch), two or four doors (two hinges, a latch), the mirrors (where the model has them, `CarSpec.mirror`). A part is its own nodes, each 2 cm outside a body node, and its panel's beams; it rests on the body by beams that only push and is held by attachments of its strength (hinges 18 kN, latches 8, the hood's and trunk's 10 and 6, clips 4, a mirror 1.5) shared by four beams each, which yield 3 mm past their rest. An attachment breaks when the body metal it is fixed to is crushed (6% of flow round it); with less than half left the rest tear, and the part comes off: a free island of nodes, frozen once still for a second, woken by a body coming near. (Attachments as stiff as the body yielded at a fraction of a millimetre: the body's own give tore a rear bumper off in a crash at the front.)
  * **Glass and lamps** (`CarSurface.panes`): the glass cut into panes by which way it faces and where (the windshield, the rear window, the roof, each side's), the lamps by corner. A pane shatters when its frame's beams strain past 0.8% (a lamp's bend past 3%), or when the door it is in comes off. Its vertices fold away to one point; a lamp goes dark. Shards fly (the particles: break events, `CarEvent`).
  * **The engine:** the front end pushed back toward the engine (its four nodes that came furthest) leaks the radiator from 8 cm (steam), the coolant runs out, the engine heats (its power falls past half) and seizes; pushed back past 50 cm the block itself breaks, and at 80 cm it is seized (smoke). A wall at 50 km/h leaks the radiator; at 100 km/h the engine stops.
  * **The look:** each node keeps a crush, a scrape and a dirt byte (`GPUPhysicsParticle.info.z`): crush from the flow of the beams on it, scrapes and dirt from how far it slid fast and at all on what it touched. The soft-mesh kernel writes each car vertex's from the nodes of its triangle into `SceneBuffers.damage` (a `uchar4` a vertex, `SceneShading.damage`), and the paint shows it in patches over its texture's coordinates (`Surface.metal`'s `carDamage`): dirt dulls it, crush cracks it to its primer, scrapes take it to primer and then bare steel (the coat gone there). Scenes without cars have no buffer and read nothing.
  * The car scene's particles (`Scene+CarDust.swift`): shards, steam, smoke, a part's bits and dust, raised by the break events through `ParticlesGPU.breakRing` as the fractured objects' dust is. The HUD lists the parts, wheels and glass off and the engine's coolant, heat and damage. `-m carsdamage` shows the wall at 50 km/h just after the hit and stopped, and at 100 km/h.
* **Far cars** (`CarPack.coarse`, `Scene.updateCarDetail`): each car but the player's has a far model too, every mesh welded and simplified to the same share (10-22k triangles, its parts and panes still its own), embedded and cached as the model is. Past 25 m from the camera (back under 20) the far one is drawn; the other is masked and shrunk to nothing (masked alone, its box still covered its car in the top level: every ray near the car walked it), and its skinning and refits wait (`CarRig.dormant`); a model just shown is skinned twice, its last frame's positions its own. Eight cars on laps: skinning 1.8 → 0.46 ms, refits 3.3 → 1.6, the frame 15.2 → 12.7 ms; the lot's picture within 0.2% of pixels. (Simplifying the near model's cabin to a quarter and what a closed car hides to a tenth saved its skinning but made rays through it slower: near cars 0.15-1 ms a frame slower, so it isn't done.)
* **Models.** There are four cars (`CarStyle`), each drawn as its own detailed model (`CarPack.entries`, `Assets/Cars/*.glb`, Git LFS, 235k to 691k triangles): every mesh of it but another variant's (an `_OLD` copy, a wide body, the engines it doesn't have), its parts by the names the models give them (`door_FL`, `hood`, `tailgate`, `bumper_F`, `mirror_L`...), its windows by theirs (`windshield`, `doorglass_FL`...), its paint, glass and lamps by their materials' names. A mesh on a named part follows only that part's triangles of the node hull, so it goes with the door or the hood when it comes off; each window is a pane of its own (it breaks and folds away), the lamps are the four corners' (a lamp's glass breaks with its corner's lamp). The crash frame is fitted to the model (`CarSpec.fitted`): the size, wheelbase, track, overhang and wheels from it, the body's shape measured at 48 stations, the belt line where the windows begin, the doors, the hood and the tailgate where the model's are (`CarSpec.spans`). A car's frame comes from its shape (the long axis of its paint's footprint, squared with its wheels), not its nodes. The vertices find their hull triangles through a grid of them (`CarSurface`): 0.5 to 1.9 s a model in release, kept in the generated cache (`CarSurface.cached`, a file per model and crash frame, 25 to 45 MB), so a car scene loads in about a second after its first time. Every material of a model is one run (the panels' and wheels' per-triangle offsets are their places in the model): its paint under the clear coat, its glass this renderer's, the rest as the model has it. Without a file (a clone without Git LFS, `METALRENDERER_CARPACK=0`) the scene has no car of that kind (it says so in its log); the presets' own profiles (key heights along the body) are only the tests' crash frames. `-m carsmodels` shows each car front and rear. `Tools/cars/inspect.py <file.glb>` prints a model's nodes, boxes and materials, for writing its entry.
  * **Credit:** four models by [KOElkast1007](https://sketchfab.com/koelkastasbers) on Sketchfab, under the [Sketchfab Standard licence](https://sketchfab.com/licenses) as their pages give it: ["Honda Civic Type-R"](https://sketchfab.com/3d-models/honda-civic-type-r-6bc1e361969849eb99b45c933fb85e2f), ["Skoda Karoq"](https://sketchfab.com/3d-models/skoda-karoq-4806b6917fe3465882c50fc28f9b990d), ["Porsche Panamera"](https://sketchfab.com/3d-models/porsche-panamera-a4045a52962f4301b34a839b9c4ed9b9), ["2024 Hyundai Santa Fe"](https://sketchfab.com/3d-models/2024-hyundai-santa-fe-a1ee29b80c844b13ba56ac7e28971a53). Converted to glTF by Sketchfab; used unchanged. They carry parts that look to come from BeamNG.drive (its `tire_01a` tyres, engines and gauges), whose own licence doesn't allow their use outside it: check the models' rights before shipping anything with them.
* **Paint** is a clear coat over metallic paint (`Scene.addPaintMaterial`; `Surface.metal`'s `surfaceSpecular`). The renderer carries one specular lobe through every path (the G-buffer's F0 and roughness, the reflection rays, the lights' highlights, the path tracer, ReSTIR), so the coat is that lobe: a dielectric's 4%, sharp (roughness 0.04). The paint under it is what the coat lets through: its colour, and its metallic flakes' own GGX lobe as its split-sum albedo (a broad lobe, about as good as diffuse in light from all round). A material marks it with a specular weight of 2 or more (`params.x − 2`: the flakes' roughness); no other material has one, and the other scenes render the same as before (shapes, sun, soft bodies, market and destruction to the bit, gallery within its run-to-run noise). `-m carspaint` shows the car close up with a coated and a plain sample ball.
* **Settings:** `carstyle`, `carcount` (the player's car and the other styles parked behind barriers), `cardemo` (`wall`: the player's car into the wall at `carspeed` km/h; `laps`: every car round its own lap on autopilot; `headon`, `breakables`, `props`: the crashes above at `carspeed`), `carassists`.
* **What it costs** (M1 Max, release build, `METALRENDERER_BENCH=carscpu`, autopilot laps, the detailed models moving): 1 / 4 / 8 cars, `cpu` 1.75 / 2.3 / 2.85 ms a frame (1.25 / 1.9 / 2.8 before phase 3's contacts and wheels' copies; 0.92 / 1.6 / 2.2 before the parts); of the GPU, the panels' skinning 0.42 / 0.97 / 1.9 ms and their structures' refit 0.61 / 1.7 / 3.4 (a parked car costs neither). The crashes (`carscrash`, full look): the head-on and the crates 9.4 to 12 ms a frame of GPU, 1.3 of CPU; the brick wall 10 ms before, 13 as it breaks and 26 at 3 s (28 and 58 before its car's structures were rebuilt; the 26 is mostly the brick dust filling the close-up, 11 ms of particles). A car's panels' structures are refitted, keeping the tree they were built with: after a crash, a door and a wheel flung off and the front folded, their boxes grew over everything and the rays took 33 ms. Once a car's box in its own frame has grown or shrunk past 1.5 times since its last build (at most every half second: its turning doesn't count), its structures are built again, one mesh a frame (`PhysicsGPU.nextRebuild`, `PrimitiveRefit.rebuilding`, `Scene.rebuiltOnDemand`): the trace, cascades and reflections 10.6 / 10.8 / 12.2 → 3.7 / 1.6 / 4.0 ms, for a frame of about 10 ms more when it happens. Driving never sets it off (the laps' refits as before).
  * **On an M4 Max** (macOS 27, Metal 4, release, medians of 3 runs, October 2026): `carscpu`'s 1 / 4 / 8 cars, `cpu` 1.02 / 1.76 / 2.05 ms a frame; the panels' refits (the `blas` pass, through the Metal 3 queue: README, "What stays on the Metal 3 queue") 0.76 / 0.81 / 0.90 ms, the step's GPU part 0.23 / 0.30 / 0.40. The crashes' stills (`carscrash`, full look) 3.7 to 4.6 ms a frame, MetalFX 1.67 of it; the brick wall at 3 s 15.2 ms, half of it the dust (the particle overlay 4.3 ms, the layer 2.1, their light 0.8: every box a ray meets hands it back to the shader on ray-tracing hardware), reflections 2.6, the trace 1.6. After a crash the car's structures trace cheaply (`carsdamage`: trace 0.3–0.4 ms, reflections 0.4–0.6), and the moving wall crash never took a `blas` pass over 2 ms: the rebuild rule is left as it is. In a CPU profile of 8 cars, a third of the samples are the worker pool's threads spinning between the step's stages (about 64 a step), a sixth the beams.
  * **A car still for a second sleeps** (`CarState.asleep`, `CarSolver.sleepAfter`), once its wheels have (the world's settle): its forces, beams, contacts and damage aren't stepped, and its nodes rest. Input or the autopilot, a moving body coming within its reach (`carBroadPhase`) or an awake car whose box meets its own (`pairCars`) wakes it, with its wheels. The wall demo with the other styles parked (`cars` "moving", `carcount=8`): `cpu` 4.5 → 3.9-4.0 ms a frame (1 car alone: 3.4-3.5), the GPU's physics pass 0.40 → 0.31 ms; its pictures are the same (stills bit for bit, the moving frame within RMS 0.04). What is left of a parked car's cost is its broad phase, which looks for what would wake it.
* **On the GPU** (`CarsGPU.swift`, `Shaders/PhysicsCars.metal`; Physics on: GPU, `METALRENDERER_SCENE=cars,physics=gpu`; automatic stays on the CPU). The same cars, stepped by the GPU's physics world: the same behaviour, not the same numbers.
  * **A car is a threadgroup.** A step's dispatch per world group of substeps runs all of a car's substeps: its nodes (432 at most) and its corners' beams in threadgroup memory, its beams a colour at a time between barriers (greedy colours, a beam and its mirror the same colour or the next, about 20 and 14 for the corners: Gauss-Seidel as on the CPU, a colour at a time), the drivetrain and tyres in registers. The wheels are the world's bodies, kinematic and of no mass to it; a wheel that comes off is handed back with its mass.
  * **Beside the frame.** A car's step is a chain of about 900 short dependent phases on one GPU core, most of the GPU idle: in the frame it cost more GPU than it saved CPU. A car world's steps run on a Metal 4 queue of their own (`Renderer.physicsAside`), a frame behind, as the CPU's steps do: the frame poses and skins where the last frame's steps left the cars, signals, and the steps run while it traces (`METALRENDERER_PHYSICS_BESIDE=0` keeps them in the frame).
  * **Contacts** in fixed-point integer sums, so their order doesn't matter and a replay is the run again, bit for bit (`testTheReplayIsTheSame`): the nodes' pushes and the tyres' kicks on bodies per body, shared by the pushes on it the group before, applied before the world's substeps (a push's speed no more than the nodes came into it and the push-out speed: summed over a group and given whole, a brick caught under a crumpled car flew 7 m); the knocks on pieces into their strain before the verdict, the give-way after it. Cars that meet are paired, a pair's cars a substep a dispatch, and after each a threadgroup per island of cars pushes each node out of the other's hull triangles, equal and opposite, the masses split (averaging the triangles' pushes made momentum: two cars head on drove off together at 2.8 m/s).
  * **The frame.** The two steps before the latest are kept, and each frame draws the bodies and particles blended at the time it shows (`PhysicsGPU.encodeDrawn`, the CPU's `Scene.shownTime`): the car's speed from frame to frame changes 4.6% on frames of 12 to 20 ms, 51% drawn from the latest step. The telemetry reaches the CPU a few frames late with each car's velocity and yaw rate, and is moved on to the frame's time (`CarTelemetry.ahead`): the chase camera stays within 4 cm of the drawn car. A car asleep in two frames' telemetry with no awake car coming close keeps its panels and structures; its box's size, from the GPU each frame, rebuilds them after a crash as on the CPU.
  * **What it costs** (M4 Max, release, medians of 3 alternating runs, whole frames, October 2026): against the CPU's steps beside the frame as the app runs them (`METALRENDERER_PHYSICS_ASYNC=1`), the GPU's cars cost 0.5-0.6 ms of GPU a frame at 1 to 8 cars on laps and 0.5-0.9 ms at 8 to 32 (`carsmanygpu`, alone and round 24 breakable walls), with the frame's CPU the same; the CPU's steps take 1.0 / 1.6 / 2.0 ms of other cores at 1 / 4 / 8 cars and 4.3 at 32 with the walls. The GPU's car step is 1.2-1.3 ms on its queue. So it is slower in frames on this Mac (automatic stays on the CPU) and worth choosing only where the cores are wanted elsewhere.
  * **Not the same:** a door that comes off settles lower; after a head-on the cars stay together (the CPU's part about 2 m); a car woken by its input or a thrown body keeps its panels for the frames until its telemetry says so (about 3).
  * **Checked** (`CarGPUTests`): settling and 0-1-4 s of full throttle within 5% of the CPU's speeds; the wall at 50 and 100 km/h (crush, parts, glass, the engine, wheels off, the events in the ring); the crates and the brick wall; head on; 4 and 16 cars on laps round the walls; the replay; the frames between steps. `-m carsgpu`, `carsmanygpu`, `carscrashgpu`, `carsvideogpu` are the CPU's modes on the GPU.
* **Checked** (`CarTests`):
  * every style settles on its springs within 8 mm, level, nothing bent;
  * the pack's ten models found with their four wheels, each fitted car settling on its springs within 1 cm, nothing bent;
  * 0 to 100 km/h in each car's time, the presets' crash frames and the fitted ones (Civic 7 to 7.3 s, Karoq 9.8 to 10.3, Panamera 5, Santa Fe 6.8 to 7), within 3° of straight;
  * braking from 100 km/h in 35 m (the Civic), straight;
  * 0.7 g round a turn;
  * a wall at 50 km/h crushes the front 0.33 m with the cabin's floor within 1.5 cm, at 100 km/h 1 m;
  * a roof drop keeps its dents;
  * a replay and one thread against all are the same to the bit;
  * the panels start on the node hull;
  * (`CarDamageTests`) every style has its bumpers, hood and two or four doors; a wall at 50 km/h breaks the windshield, leaks the radiator (steam) and takes the front bumper off, the rear's parts staying on; at 100 km/h it seizes the engine (smoke); a pole at 40 km/h takes the front bumper off, which freezes; a side pole at a door at 40 km/h takes it off; a curb at 60 km/h takes a wheel off, a speed bump doesn't; a car sliding on its roof scrapes and dirties the roof's nodes only; a crash replays to the bit; the model's broken panes fold away and its crushed panels carry the crush.
* **Limits:**
  * A car that rebounds off a wall rolls back freely: the wheels have no rolling resistance.
  * The paint's flakes have no highlight of their own: their lobe is folded into the paint's colour.
  * The window's driving, HUD, cameras and slow motion are untested by hand.

### CPU physics on every core

The CPU step (`PhysicsCPU.swift` and the files beside it) is the GPU's reference, and a scene can run on it (`physics=cpu`). It runs on every core and gives the same numbers, bit for bit, as it did on one thread, whatever the number of threads (`PhysicsThreads.swift`):
* **A pool of workers** (`PhysicsPool`: one fewer than the performance cores, `METALRENDERER_PHYSICS_THREADS=n` for n threads in all) runs each stage's items in chunks with the stepping thread, each thread claiming a run of them at a time, a quarter of what is left over the threads (one chunk at least). Not the efficiency cores: a stage waits for its slowest chunk, and theirs are slow (on the M1 Max's 8 + 2, three buildings settling took 27.5 ms a step on 10 threads, 26.4 ms on 8, the broad and narrow phases the same either way). Which thread runs which items changes nothing: a stage's items are independent. Its atomics are C11's (`CPhysicsAtomics`), and the ticket, the count done and the count of threads inside each have a cache line of their own: on one line, a stage of 3,000 empty items took 150 µs, and now takes 36 µs. A step has hundreds of stages (a colour of contacts or joints is one, 16 substeps over), so the workers spin between them and park on a semaphore after about 50 µs without one. A stage of one chunk, or one started while another runs (a parallel loop inside another), runs on the thread that asked.
* **What stays bit for bit:**
  * Each item writes only its own elements: a body, a particle, a pair's entry, or, within a colour, its pair's two bodies, link's two particles or tet's four, which no other item of that colour shares. A contact pair writes its two bodies after every pair before it on them, in the colours' order (below).
  * Jacobi passes read a snapshot taken before them: the particles' solve, wake, settle, and the fracture verdicts and breaks.
  * Nothing adds floats across chunks. The liquids' sums (the bodies' impulses, MPM's grid) were already fixed-point integers, so they are atomic integer adds, the same total in any order (as on the GPU).
  * Serial stays serial: the colouring's last greedy pass and its rest, the ragdolls' settling, breaking welds, commands.
* **What made the step fit for threads:**
  * Stages read and write raw buffers (`StepBuffers`, `ParticleBuffers`, `HairBuffers`, `FluidContext`). Swift moves an array out of its property while its buffer is lent, so a stage never reads the world's arrays through the world.
  * Collision reads shapes from a flat table without counted references (`PhysicsShapeTable`: SDF nodes, planes, samples, baked grids). Ten threads asking one shape's distance contended on its arrays' reference counts, and hair took 87 s instead of 1.6 s.
  * The broad phases' cells are flat arrays behind an open-addressed table (`PhysicsCellGrid`), with each cell's items in the order a dictionary of arrays had them.
  * The bodies' grid has levels (`PhysicsLevels`): each level's cells are twice the size of the one before, and a body goes in the first whose cells are twice its reach. A query looks at each level's cells within its reach plus half that level's cell, so it finds every body within reach, as one grid sized by the largest body did (the GPU's), and the nearest 16 are kept by a total order. Sized by the largest body, a fractured building's cells were the size of the building, its whole being a body. Sized by the largest piece (1.5 m against a median of 0.33 m), each of a heap's cells held hundreds of candidates.
  * Manifolds have four fixed slots, and partners and neighbours are kept nearest first as they are found (the same as sorting all of them: the order is total). None of this allocates per item: `Tools/perf/hotcalls.py` holds the stages to the fast subset (`Tools/perf/hot-functions.txt`).
* **Contacts without a stop for each colour** (`PhysicsCPU.eachColour`). A substep's two contact passes took a stage a colour, about 50 a pass, most of them a few pairs. Now each pass is one stage:
  * Once a step, each pair of the colours' order (`pairOrder`) gets the pairs before it on its two bodies (the ones it waits on) and its depth, the most pairs it waits on in a row. The pairs are handed out by depth (`pairSchedule`), in chunks of 16.
  * A chunk waits only for the chunks with the pairs its pairs wait on (`pairWaits`), then marks itself done (`pairDone`, a cache line a flag). So each body sees its pairs in the colours' order, and each pair sees its bodies as the colours one at a time would leave them, bit for bit.
  * Chunks are claimed one at a time (`PhysicsPool.parallel`'s `single`), in order, and a chunk waits only on chunks before it: the first chunk not done has nothing left to wait for, so a pass always moves on.
  * Three buildings at 11 s (8,100 pairs, 46 depths): the two passes 9.2 → 7.7 ms a step. On the efficiency cores too it was slower than a colour at a time, because their chunks held the rest up. Chunks of 8 and 32 were about as fast, 4 and 64 slower, one pair at a time several times slower; a chunk of one depth only was a little slower.
* **Skipping what can't change:**
  * A pair neither of whose bodies moves (asleep, held, kinematic or static), other than a weld, is passed over in the solves: its push is 0 and no kick follows.
  * At a step's start, a pair whose two bodies are bit for bit as they were at the last step's start, with the same partner, keeps the contacts found then (`NarrowMemo`): that is what `collide` would find again. A pair found again mid-step isn't kept. The check comes before the partner's record is read and before the weld's: the contacts were found with no weld alive between the two, a weld only breaks, and a reset (which brings them back) drops the memo.
  * A refresh goes over the pairs the colours have, in entry order (`pairEntries`), not over every entry: three buildings settling, 8,000 pairs of 170,000 entries, where it read the partner of each of 24,000 owned. Entry order keeps a body's pairs together on one thread.
  * A body's samples' world points are worked out once a narrow phase (`SampleCache`), by the first thread that wants them. Each pair a body was in worked them out again: 2.3 million samples a step, three buildings settling.
  * An SDF node at its shape's origin, unturned and unscaled (a fractured piece's object and cell), skips the turn into its space. That gives the same point back, but for a zero's sign, which no primitive's distance tells apart away from its origin: a sample's distance 32 → 23 ns. A cell's planes checked first, or stopping the planes once a sample is out of reach, was slower: the branches cost more than the planes they saved.
  * The broad phase reads each grid item's position and reach from a packed array in the grid's order, made once a step (`broadItems`): 1.7 million items a step, most of them past reach. With fractured objects, each body's box in the world (`PhysicsBoxFrame`, its axes and centre) is made once a step too, not twice for each of 150,000 box tests.
  * The colouring marks its candidates on every core and gathers them in order. Its counts walk those 8,000 pairs, not all 170,000 entries, and its rounds walk a list of each candidate's neighbours made once (`pairAdjacent`) instead of the bodies' entries.
  * The substeps' body loops (integrate, the velocities) go over the bodies that can move (`movingBodies`), listed after the liquids, which wake what they push.
  * The box test between two pieces stops at the first axis that parts them.
  * A body whose partners can't have changed keeps the last step's (`BroadMemo`): it is bit for bit as the broad phase read it then (pose, speed, radius, shape, flags), so is each partner it kept, and no body that changed (in a grid of their own) reaches it now. Its partners are the nearest 16 within reach by a total order, so a body that changed, kept no place among them and doesn't reach it now can't make it keep others. The statics, the shapes and the parameters must be as they were too. A settled heap's sleepers keep theirs: three buildings at 25 s (500 of 6,152 pieces awake), the broad phase 5.1 → 3.1 ms; the digests, at 25 s too, are the same.
  * A body that is as it was, but that a changed body reaches or one of whose partners changed, takes its partners from the last step's (`memoPartners`, with each partner's key kept: `broadKeys`). Its candidates now are the last step's that didn't change, plus the changed bodies that pass the test now. If its list wasn't full, it held all its candidates then. If it was full and none of its partners changed, the candidates it dropped are still farther than all of them. Either way the nearest 16 of those are its partners now. A full list that lost a partner runs its whole query.
* **Behind the frame** (`PhysicsStepper`, `PhysicsSettings.asynchronous`, "CPU physics behind the frame", on by default):
  * A CPU-stepped scene's world steps on a thread of its own. Each frame asks for the steps up to its time, with the body the mouse holds then, and draws the bodies where the steps before left them (a copy-on-write snapshot of bodies, particles, hair and fracture state).
  * A pick, a shot or a blast waits for the steps asked before it (`Scene.withPhysics`), so it lands on the same step as it would in the frame. Paused, or a still, the frame waits for its steps.
  * Benchmarks step in the frame unless `METALRENDERER_PHYSICS_ASYNC=1`. "CPU physics on every core" (`physicscores`) is the pool's switch.
* **What it costs** (M1 Max, 10 threads):

  | World (each scene's digest run) | One thread (main) | Every core |
  |---|---|---|
  | Massive building, 8 s (4,127 bodies) | 33.5 s | 4.7 s |
  | Liquids, 2 s | 22.2 s | 3.8 s |
  | Muscles, 2 s | 11.5 s | 1.5 s |
  | Soft bodies, 3 s | 6.3 s | 1.4 s |
  | Physics, 4 s | 4.2 s | 1.2 s |
  | Destruction courtyard, 10 s | 3.8 s | 1.4 s |
  | Ragdolls, 4 s | 1.5 s | 0.9 s |
  | Hair, 3 s (parallel before) | 1.6 s | 1.1 s |

  Three buildings (`buildings=3`, 10,637 bodies, 6,049 of them enabled once the buildings are down), a step from 10 to 13 s while the heaps settle, M1 Max (bit for bit the same as before, digests checked):

  | | Before (PR #91) | Now |
  |---|---|---|
  | One thread | 480 ms | 395 ms |
  | Ten threads | 88 ms | 66 ms |
  | Broad phase, ten threads | 17.7 ms | 5.0 ms |
  | Contact solves, ten threads | 34.6 ms | 28.0 ms |

  Three buildings' first 7 s, every core: 9.0 s, now 7.9 s; the massive building's 8 s: 4.85 s, now 4.25 s. Settling, their pieces didn't sleep (at 20 s, 4,605 of 6,060 were awake): now they do (Destruction, "Heaps that sleep"), and a step at 25 s is 20 ms, from 66 ms; the frame thread's 34 ms, from 79 ms, in the benchmark from 10 s.

  With the broad phase's memo and small colours on the stepping thread (Skipping what can't change), three buildings' step at 25 s is 17.4 → 13.5 ms (500 pieces awake), and the benchmark's settling rows (from 10 s, the steps in the frame) 31.1 → 29.2 ms on the frame's thread, against the GPU's 29.7 ms physics pass.

  Then the contacts without a stop for each colour, the performance cores only, and the narrow, broad and colouring work above, bit for bit the same (main's digests, and three buildings at 26 s). A step of three buildings, M1 Max:

  | Stage, a step | At 11 s, before | At 11 s, now | At 26 s, before | At 26 s, now |
  |---|---|---|---|---|
  | Broad phase | 4.0 ms | 1.9 ms | 2.3 ms | 1.1 ms |
  | Narrow phase, at the step's start | 3.8 ms | 2.3 ms | 1.4 ms | 0.8 ms |
  | Colouring | 2.2 ms | 1.2 ms | 1.5 ms | 0.7 ms |
  | Narrow phase, the refreshes | 7.9 ms | 4.9 ms | 2.7 ms | 1.5 ms |
  | Contacts' pushes | 5.5 ms | 3.7 ms | 2.8 ms | 1.7 ms |
  | Contacts' kicks | 4.9 ms | 3.3 ms | 2.4 ms | 1.5 ms |
  | Whole step | 29.1 ms | 18.0 ms | 13.9 ms | 8.0 ms |

  (Two copies of the world stepped in turn, each stage timed, 60 steps from each second; before is main's step, on 10 threads.)

  Over the benchmark's settling time (11 to 15 s), a step is 14.4 ms on average, under a 60 Hz frame; it is 18 ms at 11 s, as the heaps start to settle.

  On the frame's thread (`METALRENDERER_BENCH=destructioncpu`, the first 5 s moving, at the physics look), the massive building goes from 9.8 ms with the steps in the frame to 2.9 ms behind it. Three buildings (over 10,000 bodies) go from 19.0 ms to 5.4 ms, with an 11.0 ms GPU frame. The same three buildings stepped on the GPU make a 23.6 ms frame.
* **Checked:** `PhysicsThreadsTests` steps every physics scene's world (physics, ragdolls, hair, soft bodies, muscles, liquids, the courtyard through its demo, the massive building, three buildings) on one thread and on all of them: the same bytes. `testDigests` (`PHYSICS_DIGEST=1`) prints each world's hash after its seconds, and those match a build of main from before the threads. `testTheStepperStepsAsTheFrameDoes` checks the stepper against stepping in the frame: frames of uneven lengths, a grab held, a blast between, the same bytes.
* **Limits:**
  * The grids are built on one thread.
  * A stage hands out its chunks through one ticket: its claims queue on one cache line, about 5 µs a stage. The contacts' passes wait on their pairs' chains (46 depths, three buildings at 11 s): timed without the waits (their numbers wrong), they took 6.4 ms a step, against about 7 with them.
  * A body whose full list of partners lost one runs its whole query again, and the grids are built from every body each step.
  * With three buildings the frame's own CPU time is mostly the renderer's per-instance work, not physics.
  * The workers spin for about 50 µs after each stage, which costs power.
  * Not yet tried by hand in the window: grab, shoot and blast with the stepper on.

### Neural rigid bodies

A network trained with MLX Swift steps piles of boxes, spheres and cylinders in place of the solver's substeps (`Sources/NeuralPhysics/`, the trainer `Sources/NeuralPhysicsTrainer/`, the scene `METALRENDERER_SCENE=neuralpile`). It's a research prototype: it learned from this engine's own CPU solver, and it is judged against it.

* **The hook** (`PhysicsStepper.swift`): a world with a `RigidBodyStepper` runs its step as ever up to the substeps (its commands, the broad and narrow phase, waking), then the stepper moves the bodies, then the step ends as ever (`settle`: who sleeps). `SolverStepper` is the solver as a stepper, bit for bit the same steps as none. Only the CPU steps a world with a stepper, and only one with bodies alone (`stepperBlockers`: no particles, cloth, joints, soft bodies, fractured objects, cars or liquids).
* **The network** (`ContactGNN`, encode-process-decode over the step's contacts, 8 rounds of 128 wide): a node per body (its velocities over the last three steps, its rotation, shape, mass, inertia, friction, restitution, and a grab's pull), an edge per contact pair from the step's own narrow phase (both ways between bodies, one way from a static: any SDF, heightfields too). Positions never enter, so a pile moved anywhere steps the same. It predicts each body's change of step velocity, (x(t+1) − x(t)) / dt, and its turn; the bodies are moved by that. Its sum over each body's edges is in a fixed order, so a replay gives the same bits (MLX's GPU scatter-add didn't, and a pile turned the last bits into metres within a second).
* **Shots, blasts, the grab and sleep.** Shots and blasts are the world's commands (`PhysicsWorld.command`): they change the bodies' velocities at the step's start, before the stepper, which takes the change into its velocity history as training did (`commandsWillRun`, `NeuralStepper`); a replay does them again. The grab is the solver's own pull, applied to the held body after the network's step (`Rollout.hold`): the solver always keeps the held point within about a centimetre of the target, so the network never learned to pull from further, and on its own the held point trailed 32 cm behind (15 mm with the pull; the solver 11). Sleep is the engine's rule, unchanged.
* **The scene** (`Scene+NeuralPile.swift`, `NeuralPilePlayer.swift`): one of the training generator's piles by seed (`pileseed`, default 269, a test seed the network never saw: 182 bodies over a bowl, a box and a ramp; `pilefar`: the far set's 600 to 1500 bodies), its world the training world body for body, with its seed's own shots and blasts. **N** cycles the network on the GPU (the default: "The whole step on the GPU" below), the network on the CPU and the solver (the scene starts again). **1** grab, **2** shoot (the training ball, 14 m/s from the camera), **3** blast (1.5 m, 5 m/s). A box in the corner shows the network's ms a step. The network is `Assets/NeuralPhysics/pile.safetensors` (Git LFS, 4 MB), loaded once and stepped in float16 (see "Precision" below).
* **Training** (`NeuralPhysicsTrainer`, data and runs in `~/MetalRendererNeuralPhysics/`, outside git; release build: `swift build -c release --product NeuralPhysicsTrainer`):
  * `generate piles-1 --episodes 1000`: 10 s piles on the solver, 16 to 512 bodies (far ones 600 to 1500), dropped, spilled or stacked over 1 to 6 statics, a fifth with a grab, a fifth with shots or blasts; episodes are seeds plus the states, `check` replays them to the bit. `prepare` finds each step's contacts again (the same code as the runtime, bit for bit the solver's).
  * `train gnn-1 --data piles-1 --model gnn` (one-step, GNS's noise on the history, Huber loss), then `finetune gnn-2 --from gnn-1` (pushforward: unroll the network a few steps, train back to the true motion, a penalty on deepened overlap), then `finetune rest-a --from gnn-2 --steps 6000 --rest-share 0.25 --rest-weight 10` (the app's network): a quarter of the items are settled piles woken where they lie, and bodies at rest in truth weigh 10 times in the loss. Their errors of a few cm/s are a few per cent of the targets' spread, so without the weight nothing taught them to stay still; more fine-tuning without it made rest worse, and targets of no velocity (`--rest-targets stop`) instead of back-to-the-true-pose did no better.
  * `eval rest-a`: the test split's 100 piles and 20 far ones, rolled out from row 0 and from row 300 against the solver, with a chaos floor (the solver nudged 0.1 mm), split by piles with a grab, with shots or blasts, and with neither, and the rest test; `report.md` and `eval.json` in the run. `rest <run>|solver` runs the rest test alone (`RestTest.swift`: each pile's last row, if most of it sleeps there, woken where it lies with no velocity and stepped 3 s; nothing should move), and `finetune` prints it at each validation. `export rest-a` writes the app's file. `spec <seed>` prints what a seed builds; `bench-stepper` and `bench-curve` time the stepper (`--module` with training's forward), `bench-network` the network alone; `explosions rest-a` rolls every test pile out from row 0 several times, nudged 0.1 mm, and counts the rollouts that explode.
  * A neighbour MLP (`--model mlp`) was the other candidate: a third of the cost and less jitter at rest, but a fifth of the far drops exploded.
* **How close** (`eval rest-a`, November 2026): one step, 0.04 of a body's radius and 2.7°; ten steps, 0.5 radii. Past about 60 steps of a drop no simulator stays close, the solver nudged a tenth of a millimetre included, so a drop is judged on its first steps and settled piles (from row 300) up to 300 steps: 0.17 radii and 6° at 60 steps, 1.1 radii at 300 (far piles 0.62). Explosions are a rate, not a count: whether a body flies off a chaotic drop is a draw, and one rollout a pile gave 0 to 3 of 120 piles by the last bits alone. Rolled out several times, nudged 0.1 mm (`explosions`), 0.8% of the usual drops explode (3 of 400, nearly all seed 769) and 1.2-1.7% of the far ones (3 to 4 of 240, two piles: seeds 100009 and 100018), with training's forward and the stepper's alike. Overlap: the deepest per step averages 25 mm through the drops against the solver's 18 (far piles 86 against 77), and 14 against 13 on settled piles (the drops start with bodies overlapping, up to 37 cm in both).
* **Sleep and rest:** in the rest test 97% of the woken bodies are asleep again after 3 s (the solver 87%; gnn-2, before the rest fine-tuning, 75%), at 1.4 mm/s on average (the solver 4.0) and 2.4 mm from where they lay (the solver 5.9). In the scene (seed 269, `-m neuralpile` and `neuralpilereal` print the counts) 145 of 182 bodies sleep at 10 s against the solver's 164 (gnn-2: 109), and more than the solver's at 3 s (108 against 71): the network brings bodies to rest a little sooner.
* **What it costs** (M4 Max, release, ms a step): the stepper (network on the GPU, the step's own broad and narrow phase and settle on the CPU) against the solver, on tiles of seed 39's pile on a plane (`bench-curve`, 120 steps after 10; two alternating rounds, `--module` for training's forward):

  | bodies | stepper | of which network | solver | stepper / solver | with training's forward |
  |---:|---:|---:|---:|---:|---:|
  | 256 | 1.32 | 1.02 | 1.38 | 0.96 | 1.76 (1.29) |
  | 1024 | 2.60 | 1.62 | 3.66 | 0.71 | 6.62 (1.77) |
  | 4096 | 12.6 | 9.1 | 13.5 | 0.93 | 20.0 (1.48) |
  | 16384 | 44.6 | 29.9 | 51.8 | 0.86 | 66.0 (1.28) |

  The app's pile (seed 269, 182 bodies, `bench-stepper`, 10 s): 1.24 ms a step against 1.55 with training's forward; the solver's 0.77 there, its pile asleep sooner.
  * **The stepper's forward** (`GNNInference`, `ContactGNN+Inference.swift`): the same network and weights as training's module, in fewer GPU passes, its outputs within about 1e-5 of the module's (ContactGNNTests; `eval rest-a` gives the same errors, rest test and determinism). A round of message passing was 19 passes, each writing its result for the next; it is 10. The edge update's first layer over [e, h_s, h_r] is three products, the node parts taken per node before the gather (N rows, not E); one kernel gathers and adds them with the ReLU; one adds LayerNorm's result to the residual; one sums each body's incoming edges in their fixed order and writes them beside h as the node update's input. The network alone on one graph: 256 bodies 1.37 → 0.94 ms, 1024 2.63 → 1.45, 4096 8.7 → 3.5, 16384 40.4 → 15.2 (`bench-network`).
  * **The edges padded to a bucket** (up to 1/16 more, never fewer than the largest bucket yet unless they fit in half): MLX's buffer cache gives an array a cached buffer only up to two pages larger than it asks, so with each step's own edge count every one of a round's [E, W] arrays had a new buffer allocated. The graphs of 8 steps in turn took 9.3 ms against 4.2 for one graph again and again (4096 bodies); padded, 4.1.
  * **A settled step calls no network:** with no body moving, the outputs aren't read.
  * In a run the network takes about twice its time alone at 4096 bodies and up (9 against 3.7 ms): the GPU waits while the CPU steps, and it starts the next call slower (one graph, a solver step between calls, 5.4 against 4.2 ms; each step's own graph between solver steps 8-10 ms). In the app the frame keeps the GPU busy. What is left at small sizes is about 90 passes in a row (0.9 ms at 182 bodies, whatever their count below about 500).
  * **Precision** (`GNNInference.Precision`, `--precision` on `eval`, `rest`, `explosions`, `bench-stepper` and `bench-curve`; `bench-network` times them all): the same network and weights in fewer bytes each. The app steps in float16 (`NeuralModels.precision`); the trainer's tools default to float32.

    | | float32 | float16 | bfloat16 | int8 | int4 |
    |---|---:|---:|---:|---:|---:|
    | weights | 3.94 MB | 1.97 MB | 1.97 MB | 1.16 MB | 0.67 MB |
    | settled, 60 / 300 steps (radii) | 0.171 / 1.143 | 0.171 / 1.145 | 0.166 / 1.119 | 0.167 / 1.114 | 0.246 / 1.768 |
    | rest test, asleep at 3 s | 97% | 97% | 97% | 97% | 44% |
    | explosions, usual / far (4 rollouts a pile) | 3/400, 3/80 | 3/400, 0/80 | 0/400, 0/80 | 6/400, 1/80 | 6/400, 1/80 |
    | deterministic | yes | yes | yes | yes | no |
    | stepper / solver, 4096 / 16384 bodies | 0.93 / 0.82 | 0.75 / 0.61 | 0.84 / 0.61 | slower | slower |

    float16 and bfloat16 keep the latents in that type (sums and norms in float) and are as accurate as float32 by every measure; they are 1.2 to 1.4 times faster from 4k bodies up and the same below 1k, where about 90 passes in a row are the floor. int8 and int4 are MLX's group quantization (groups of 64; the encoders' first layers stay float32): slower than float32 (the weights are 4 MB, so nothing waits on them, and the quantized product pays to unpack them), int8 explodes more often (seed 919 in each of its rollouts), and int4 breaks rest and determinism.
  The features (the graph's arrays) are 2-7% of a step and the moves under 1%. In the app the steps run on the physics thread, beside the frame.
* **The whole step on the GPU** ("Network on the GPU", `stepper=neuralGPU`, the scene's default; `NeuralGPUStepper`, `Shaders/NeuralStep.metal`; the plan `.claude/plans/neural-gpu-step.md`): the world's GPU physics step with a `GPURigidBodyStepper` (PhysicsStepper.swift) in place of the solver's substeps, everything in the frame's command buffer, no CPU waits. A step: the commands (shots, blasts and wakes without fractured objects: `physicsCommandKernel`), the broad phase, waking, the narrow phase, then the stepper's graph (the history of velocities, the edges in the CPU's order, the nodes, each node's incoming edges as a CSR, built with scans and no atomics), the network (GNNInference's network as engine kernels, a round of message passing in two fused passes: `neuralEdgeBlock`, the edge update's two layers with the gather of its ends and the LayerNorm and residual, and `neuralNodeBlock`, the incoming sum, the node update and the next round's node parts, and the decoder a third, `neuralDecoder`; on 8 or 16 rows a threadgroup, the intermediates in threadgroup memory, `simdgroup_matrix` products; the weights in one buffer, `GNNWeightPack`, float32; the edge passes dispatched from the GPU's own edge count), the moves and the held body's pull, then the solver's settle. Nothing goes through `setBytes` per step (a still's catch-up encodes hundreds of steps a frame).
  * **How close** to the CPU's: the graph from the same world, the same edges and order, the features within 1e-5 (`NeuralGPUStepperTests`); the network on the same graph within 1.1e-5 of GNNInference's (`NeuralGPUNetworkTests`); a whole step from the same world and contacts within 4.8e-7 m of `NeuralStepper`'s (`NeuralGPUMoveTests`); the same bits every run. The GPU's narrow phase is the CPU's algorithm in fast math, and its manifold's choices (which candidate stays, which point gives way) flip on rounding: a pair's deepest separation is within 2e-4 m at p99, 1.1 cm at worst, mostly spheres on boxes (`GPUStepperHookTests`). So a pile on the GPU parts from the CPU stepper's over a few seconds, as any two simulators do, and settles alike (asleep at 3 s, GPU / CPU: 101 / 97 of 182, 581 / 602 of 1024, 2328 / 2358 of 4096, 9414 / 9219 of 16384).
  * **What it costs** (M4 Max, release, `-m neuralpilecost`: tiles of seed 269's pile, 240 frames of a drop, one step a frame; the GPU ways' physics pass, the CPU ways' frame CPU less its own 0.3 ms):

    | bodies | network on the GPU | network on the CPU | solver on the GPU | solver on the CPU |
    |---:|---:|---:|---:|---:|
    | 182 | 0.67 | 1.2 | 1.95 | 1.1 |
    | 1024 | 0.99 | 2.1 | 3.29 | 2.2 |
    | 4096 | 2.31 | 6.3 | 10.73 | 7.7 |
    | 16384 | 7.64 | 19.0 | 40.74 | 28.1 |

    With the network on the GPU the frame's CPU is 0.4 to 2.3 ms (the GPU path's poses and snapshot, as the GPU solver's), against 1.5 to 19.3 with it on the CPU. It is the cheapest way at every size: 2.9 times the GPU solver's speed at 182 bodies and 5.3 times at 16k. Fusing a round's ten passes into two (and the decoder's into one) halved it (1.46 / 1.74 / 3.90 / 13.34 ms before); the blocks' size mattered more than the fusion: at 32 rows a threadgroup (32 KB, one group a core) the network was four times slower than unfused, at 8 or 16 rows (4 or 8 KB) twice as fast. The network alone (`NEURAL_GPU_TIMING=1`, `NeuralGPUNetworkTests.testTiming`): 0.28 / 0.52 / 1.46 / 5.03 ms at 198 / 990 / 4158 / 16434 bodies, against GNNInference's (MLX) 1.03 / 1.36 / 2.96 / 9.46. Encoding the network's 20 passes (8 rounds) costs the CPU 3 to 5 µs a step (the same table's last column): the passes' ops are written once when the stepper is made, so a step only binds pipelines, buffers and op slots (it was 34 µs when each step rebuilt them from the weights' names), which matters for a still's catch-up of hundreds of steps in one frame.
  * **float16 doesn't pay on the GPU** (`NeuralGPUStepper.Precision.float16`: the weights, latents and intermediates in half, the products accumulating in float, 32 rows a group for big piles): 0.24 / 0.51 / 1.46 / 4.61 ms for the network alone, at most 14% under float32, its output 0.026 from float32's (GNNInference's float16 is as far). The blocks aren't bound by memory and the GPU multiplies half no faster, so the stepper runs float32 (the CPU stepper's float16, 1.2 to 1.4 times faster there, is MLX's).
  * **Where the time goes** (release, `METALRENDERER_PHYSICS_PARTS=1`, ms at 182 / 1k / 4k / 16k bodies): broad phase 0.15 / 0.18 / 0.20 / 0.27, narrow phase 0.09 / 0.18 / 0.49 / 1.72, the stepper (graph, network, moves) 0.47 / 0.64 / 1.57 / 5.52, settle 0.08 / 0.09 / 0.09 / 0.56.
  * **Learned contacts, tried and not kept:** a cheap probe in place of the narrow phase (`ContactProbe`: each side's surface point nearest the other's centre and the other's distance there, every broad-phase pair, 1.77 times the edges; `prepare --contacts probe`, `train --contacts probe`), trained as rest-a was (probe-1, probe-2, probe-a). It rests as well (99% asleep at 3 s in the rest test) and is within 12% on errors, but explodes four times as often (14 of 400 rollouts, 13 of 80 far, against 3 and 3), late, on settled piles: one point a side doesn't hold a box on a face as a four-point manifold does. And the narrow phase was 6-12% of the GPU step then (12-23% since the network's fusion), less than the larger graph would add to the network. The narrow phase stays (`.claude/plans/neural-gpu-step.md`, "The gate").
  * **Limits:** a 128-wide contact GNN on the narrow phase's contacts, in float32 (the CPU stepper's float16 is a CPU-side copy); the edge latents sized for every pair a body can list (32 edges a body: 16 MB each per 1k bodies); the GPU solver for comparison runs the scene with the backend set to the GPU (`backend=gpu`), and then has no shots or blasts.
* **Benchmarks:** `-m neuralpile`, `neuralpilegpu` and `neuralpilereal` (the same seeds: the network on the CPU, on the GPU, the solver): stills at 1, 3 and 10 s, the far pile, a heightfield, seed 669's shots and blast, then 10 s moving; each setting prints its sleepers and the stepper's time by part. `video.sh -m neuralpilevideo` films seed 669 with each; `video.sh -k -m neuralpileshowcase` films what the network steps, a shot each (a drop, a spill, a stack, a heightfield, shots and a blast, a far pile with its arch) and seed 269 by the solver, to caption and join.
* **Checked:** `NeuralStepperTests` (the world stepping itself, with its commands and a grab, gives the bits the evaluation's rollouts give; a replay the same), `NeuralPileTests` (the scene's world is the training world; its shots fly), `ContactsTests` (contacts found again are the solver's), `RolloutTests`, `ContactGNNTests`, `GraphWriterTests`.
* **Big piles and their cost:** `pilebodies` tiles the seed's pile to that many bodies on a plane (`PileScene.tiled`); `-m neuralpilecost` times the four ways at 182, 1k, 4k and 16k bodies (the table above) and prints their sleepers at 3 and 5 s.
* **Limits:**
  * A pile settles a little sooner than the solver's (above), and the held point trails a little further on far piles with shots (28 mm against gnn-2's 21; the solver 14).
  * It costs about what the solver does: 0.7 to 0.96 of its time on drops of 256 to 16k bodies, but 1.6 times on the app's settled pile of 182, where about 90 GPU passes a step are the floor and the solver's sleepers cost it little.
  * Only boxes, spheres and cylinders (`PileShape(sdf:)`), and only the training world's frictions and 16 substeps' look.
  * Xcode's Debug scheme builds MLX's C++ unoptimised, so the network is about 3.5 times slower there (`Tools/devflags.sh` adds `-Xcxx -O2` for the dev build).

### Particles

GPU particle effects as modern engines run them (Niagara, VFX Graph), but **ray traced**: their particles show in the camera's view, in reflections and in shadows (`Particles.swift`, `ParticlesGPU.swift`, `Shaders/ParticleSim.metal`, `Shaders/ParticleTrace.metal`), with the same steps on the CPU as their reference (`ParticleMath.swift`, `VFX/VFXInterpreter.swift`). Its effects are graphs (VFX graphs, below). The **Particles** scene (`METALRENDERER_SCENE=particles`, `Scene+Particles.swift`) is a dark studio with a glossy floor:
* a brazier's fire (flames, and a flickering light in them), the heat haze over it, and its smoke carried up the fire's column of hot air (`ParticleField.plume`: drawn in low down, spread out high up), as the haze is;
* a grinder's wheel throwing sparks off its rim where a steel bar is pressed on it (a hot glow at the contact), sparks that bounce off the floor, a crate and whatever else they meet, leaving puffs of smoke where they die;
* a swirl of magic motes in curl noise round a plinth, and wisps trailing glowing ribbons through it;
* rain on the right under a lamp in the ceiling (a spot light): lit along its fall, splashing in the pool of light where it lands;
* bursts of rubble on the left: stone chunks (mesh particles, real geometry) that tumble, bounce off the floor, the crate, the brazier and the plinth, and kick up dust that a little whirl of air carries.

The showcase's motes (embers, bubbles, dust, runes) are particle effects too. The scene's keys:
* `budget=1`: every emitter's rate, bursts and pool times this (0.25 to 4);
* `particleshadows=1`, `particlereflections=1`;
* the view's `particlescale=1`: the camera's layer at the traced size, or 0.5 for half.

* **An emitter** (`ParticleEmitter`, what an effect's graph lowers to: VFX graphs, below) holds:
  * where particles are born (a point, a sphere or its surface, a disc, a box, a ring), how many (a rate, and bursts that can repeat), how long they live and how fast they leave;
  * the forces on them: gravity's share, drag toward the air, the scene's wind, **curl noise** (analytic, or the baked tile), a vortex and a pull toward a point, and a **vector field** (`ParticleField`: a grid of velocities it follows or accelerations; `ParticleField.vortex` is a rising whirl);
  * what they bounce off, as a ball of `collisionRadius`: the system's planes, spheres and boxes; **SDF shapes** (`ParticleCollider.shape`: an instance of one of the scene's SDF shapes, by its distance and gradient); and with `collidesWithScene` the scene's own geometry, by a ray along each step;
  * how they look: size and three colour keys over their life, a flipbook, emitted light or lit, an orientation, spin, soft distance, whether they cast shadows; or a **mesh** (`mesh`) instead of a billboard; and a **trail** (`trail`).

  A **child** emitter spawns `perEvent` particles where its parent's die or collide, with a share of their velocity (`trigger`).
* **The step** (1/60 s, counted from the start, as the physics') is three dispatches, and the CPU never reads a count back:
  * **begin** (one SIMD group, a thread an emitter): what each asks for (its rate's births over the step less those before, so a fraction carries; its bursts; or its parent's events), clamped to its dead count; its pops off its **dead list** (a stack of its free slots); the indirect arguments for the next two.
  * **emit** (a thread a newborn): its slot from the dead list (no atomics: begin knows each emitter's top), its birth from its seed (its emitter's and its spawn id's hash: a particle is the same whatever slot it has), moved and aged by a random share of the step so a stream has no layers; appended to the **alive list**.
  * **simulate** (a thread an alive particle): aged (the dead pushed back on their emitter's dead list, and an event written if it has children), the forces, `exp(-drag dt)` toward the air, semi-implicit Euler, the colliders (bounce and friction); the survivors appended to the other alive list with one atomic a SIMD group, which the next step reads. A trail's particle writes its place into its ring every few steps.
  * **Curl noise** is the curl of three channels of gradient noise with their analytic derivatives (Quilez's quintic "noised"), so the flow is divergence-free: particles swirl without bunching. The **baked** tile (`bakedCurl`) is the same curl from noise whose lattice repeats, 32^3 nodes read trilinearly: one read for 24 gradient hashes, and the same statistics, though not the same plume.
* **What rays meet.** After the steps a pose pass packs the alive particles' records (centre, size, axis and spin, colour, flipbook frames) and **boxes** at the front of each structure's range. The CPU bounds how many can be alive (each emitter's births within its longest life, children's through their parents': the counts telescope, so any window is two evaluations), and the builds take only that many.
  * Two primitive acceleration structures of boxes are built every frame (`.preferFastBuild`): the shadow casters' and the others'.
  * The trails' ribbons are a third: **flat Catmull-Rom curves** (Metal's curves that face the ray), a ring of a particle's places and its head, tapering to nothing and fading along it.
  * All of them are separate from the scene's TLAS, so nothing else pays for them, and the particle queries run only to the opaque hit.
  * Nothing is committed: the queries' loops take each box and work out the **billboard** the ray sees in it (a disc square to the ray, a quad along the velocity or an axis turned to face it, or one fixed in the world), so a particle is the same shape to camera, shadow and reflection rays, which a camera-facing quad isn't.
  * **Mesh particles** are instances the scene reserves, a pool slot each, posed every frame ahead of the TLAS update (a frame behind the billboards, whose steps trace the TLAS); a dead one is shrunk to nothing at its emitter. Their own collision rays pass their own instance.
* **Flipbooks** (`ParticleTextures.swift`: dot, smoke, flame, spark, streak, ring, rune, bubble, 8 x 8 frames of 64 pixels each) are generated at load and cached; a box is trimmed to how far its kind's pictures reach. After them come three aux layers:
  * smoke's **six-way light maps**: how much of a light from the right, left, top, bottom, front and behind its puff passes on, by its own density;
  * smoke's and flame's **motion** from a frame to the next, from the generator's own drift, which the camera's frame blending follows, so a lick doesn't cross-fade into a ghost of itself.
* **Translucency per ray, not a sort.** A raster particle system sorts its quads back to front (a bitonic sort) to blend them; here each ray orders its own: a **k-buffer** of the 4 nearest fragments (sorted by distance; past that the two farthest merge, as MLAB does) blended front to back. Exact, and independent of the traversal's order, up to 4; bounded past it.
* **The camera's layer** (`particleLayerKernel`, after the fog) has **soft particles** exactly (each fades over its soft distance in front of the opaque hit) and a near-camera fade, and is fogged at the particles' distance. Without upscaling the composite puts it over the scene.
  * Upscaled, it goes over MetalFX's output (`particleOverlayKernel`), not in as MetalFX's transparency overlay: that filters the overlay over time with the scene's motion, and moving sparks, motes and rain came out as faint grey streaks.
  * Billboards are at least half a layer texel wide (their opacity scaled down to match), so a spark thinner than a texel isn't hit by one ray and missed by the next.
  * Particles still too thin for the layer (under 2 texels) are left out of it and flagged. The overlay traces those pixels again at the output's size: crisp sparks, rain and motes, moving or not. It traces only those (the rest are the layer's, left before their atlas samples) and puts them over the upsampled layer: tracing everything again, a broken wall's dust puffs were sampled at every output pixel near a chip of its debris (the car crash's close-up: overlay 6.3 → 3.3 ms; the particles scene's 4x 8.2 → 6.9). Dust behind a chip is then drawn in front of it, a chip behind dust a little too bright: within 0.8% of pixels in every particle bench shot.
  * **A puff taken for a thin one** (fixed October 2026). A billboard counts as too thin when it was widened to its texel (`particleBillboard`'s `cover` under 1). With fast math, `size / size` came out a hair under 1 for some, so whole dust puffs were left out of the layer and the overlay traced every output pixel they covered again, through every box behind it. On ray-tracing hardware each box a ray meets hands it back to the shader, so it was the box visits that cost, not the shading: rejecting the puffs before their billboard math saved 0.2 ms of the 4.2. `cover` is now 1 exactly unless the billboard was widened. M4 Max, one run each: the brick wall at 3 s, overlay 4.37 → 0.26 ms and the frame 15.2 → 11.1; the particles scene moving at 4x, 3.45 → 2.12 and 17.4 → 16.2; car damage at 100 km/h 5.81 → 5.44. The dropped puffs are drawn again: the wall's dust a few levels denser (RMS 0.7); elsewhere within about RMS 2 at the sparks. What the wall's dust still costs is mostly its shadows: surfaces' shadow rays cross its faint boxes (trace 1.6 → 0.2 ms and reflections 2.6 → 1.2 without them). Choosing at each box whether it blocks, so a ray stops at the first, saved only 0.3 ms: the dust is too faint to stop many rays. Reflection rays gathering it cost 0.9 ms more. A coarse grid of its shadow density would take the box visits out of shadow rays: not done.
  * The rest is upsampled with a B-spline, each texel weighed by how near its surface's depth is (no bleeding across edges). `particlescale=0.5` halves the layer.
* **Light.** Emissive particles (fire, sparks, motes, wisps) send their colour; lit ones (smoke, rain, dust) are lit once a particle a frame (`particleLightKernel`).
  * The light comes from each of the first 8 lights, scattered isotropically (E / 4 pi per unit albedo), through the opaque scene and the shadow-casting particles between, plus the sky's mean, averaged over the frames.
  * Through the particles, an octave sum of weaker extinctions (Wrenninge's multiple-scattering approximation) lets a dense column pass on more than single scattering would.
  * The brightest light is kept apart: **six-way smoke** takes it through the maps of the directions it comes from (in the billboard's own frame) and the rest through their mean, so a dense puff is dark on its far side and glows lit from behind. Reflections take the isotropic answer.
* **Heat haze** (`ParticleEmitter.distortion`): distortion particles, simulated like any others but never drawn. Their slots sit apart from the billboards', so no structure, shadow, reflection or light pass sees them.
  * After the overlay (or the composite) and before the lens, `particleDistortKernel` bends each camera ray that crosses them in front of its surface. The bend is up to the emitter's strength (radians) times each disc's opacity over life, (1 - r^2)^2 across it.
  * Its direction is curl noise rising through the air where they are met, across the ray. The pixel reads the frame's light where the bent ray looks, unless the surface there is nearer than the haze, which keeps foreground edges out.
  * A prepass gathers the discs and the part of the view they cover; every pixel outside it is a copy (0.24 ms in all at 1920×1200, about 0.07 ms of it the copy). Bloom and depth of field take the bent light.
* **Shadows and reflections.** A shadow ray (`isVisibleBlocker`) that misses the geometry takes the product of (1 - opacity) of the casters it crosses (any order) and gets through with that chance; the denoisers and averages make it soft, as the voxels' stochastic leaves are. A caster's `shadowDensity` scales what it blocks (a billboard stands for a soft volume: at full opacity a column of smoke shadowed itself black). Reflection rays gather the particles and trails in front of what they reflect (a k-buffer of 2). Mesh particles are geometry: they shadow and reflect as any does.
* **The reference path tracer** stops a path at a particle or a trail's ribbon with the chance of its opacity (the nearest that does): an emissive one adds its light and ends it, a lit one scatters (isotropic, next-event estimation as the fog's), and the emitters before it add theirs. That is the layer's composite on average, so it checks the real-time image: the two agree on the fire, the sparks and their reflections. The smoke is brighter in it: there the flames light it, and light scatters on inside the column.
* **Checked:** `ParticleTests` (22) covers:
  * what an emitter asks for: a rate of 30 a second never two in a step, 270 over 9 s; bursts on their steps;
  * the pool: every slot alive or on its emitter's dead list, once, for 240 steps on the CPU and on the GPU; births past the budget dropped; a distortion emitter's slots apart from the billboards' and never posed;
  * children where their parents die, and splashes on the floor;
  * the noise's analytic gradient against differences, curl noise's divergence, fields read exactly at their nodes (and linear ones exactly between), the baked tile repeating and matching its curl;
  * the GPU against the CPU, with a vector field and the baked curl: the same particles alive, positions within 2e-7 m after 10 steps and 1.5e-5 after 120; with colliders and children, the same counts per emitter;
  * two GPU runs and a reset, bit-identical;
  * the alive bound holding at every step (slack 0 at times: it is tight);
  * the pose packing every alive particle once, frame after frame;
  * every posed billboard inside its box in each orientation;
  * mesh particles' instances (place, size, turn, last frame's place, the normal matrix, the descriptor);
  * trails' control points (places a stride of flight apart, oldest first, tapering);
  * the k-buffer (exact up to 4, order-free), the flipbooks (inside their trims, nothing on a cell's border);
  * a frame's reset, steps and pose each keeping their own parameters.

  Scenes without particles render bit-identically (the feature is a shader specialisation, `PARTICLES`, bit 16).
* What it costs (M1 Max: no ray-tracing hardware, so every box and curve is the shader's work; 640×400 traced, MetalFX 3x, 1920×1200 out; `METALRENDERER_BENCH=particles`). The scene's pools hold 7,040 billboards, 90 trails and 120 chunks (the table is from before the rain's lamp and its denser rain, which made the paused frame 15.3 ms and the moving one 17.4 ms; the fire's heat haze then 15.6 ms paused, the moving frame the same):

  | Setting | Build | Light pass | Camera layer | Overlay | Trace (its shadow rays) | Reflections | Whole frame (GPU) |
  |---|---|---|---|---|---|---|---|
  | Paused at 5 s | — | 0.56 ms | 0.96 ms | 1.28 ms | 2.25 ms | 4.50 ms | 14.6 ms |
  | No particle shadows | — | 0.11 ms | 1.09 ms | 1.23 ms | 1.13 ms | 2.73 ms | 11.3 ms |
  | Not in reflections | — | 0.56 ms | 0.96 ms | 1.28 ms | 2.25 ms | 2.39 ms | 12.5 ms |
  | Half-size layer | — | 0.57 ms | 0.78 ms | 1.73 ms | 2.27 ms | 4.74 ms | 14.8 ms |
  | Moving, a quarter | 1.15 ms | 0.14 ms | 0.34 ms | 0.61 ms | 1.41 ms | 2.15 ms | 10.5 ms |
  | Moving | 1.71 ms | 0.44 ms | 1.05 ms | 1.45 ms | 2.24 ms | 4.45 ms | 16.6 ms |
  | Moving, 4x | 3.17 ms | 1.50 ms | 5.60 ms | 9.26 ms | 5.45 ms | 13.51 ms | 46.7 ms |

  The steps themselves are under 0.2 ms; the mesh particles' pose 0.01 ms. Without particles the trace is 0.86 ms and the reflections 0.83: particle shadows cost most, then the reflections' gather. The overlay grows with the screen thin particles cover: at 4x, sparks and rain over most of it are traced again at 1920×1200. The build is the boxes' (about 1 ms for the bounded counts) and the trails' curves (0.7 ms for 1,260 segments). Paused, a slot's structures stay as they were built, unless the camera moves (the boxes hold the billboards as its rays widen them). Crowded particles cost the most: a dust of 2,000 big puffs where the rubble lands made the 4x frame 70 ms, each ray through it meeting hundreds of boxes; it holds 160 now.
  * On an M4 Max (hardware ray tracing; October 2026) the scene is 6.3 ms paused, 7.8 ms moving and 20.4 ms moving at 4x (particle layer 0.56 ms, overlay 0.67, reflections 1.26 paused). Until then the empty slots of a frame's box structures (those past the alive particles, up to the CPU's bound) were boxes at 1e30, and with them in it every ray met nearly every box: 42 ms paused and 350 ms at 4x, and now and then a frame's GPU work faulted and the run's numbers came out 0. The empty slots are inactive boxes now (NaN, which the build leaves out); the M1's software traversal hadn't minded. Virtual geometry's clusters mode (since removed) had the same boxes for its empty slots: the gallery's closeups went from 545–662 ms a frame to 26–36 ms.
* **Limits:**
  * Particles don't light the scene or each other (no particle lights): fire is lit by a light placed in it, and smoke over it is darker than the path tracer's.
  * GI rays don't see billboards or trails; glass and liquids don't bend the rays that see them. Trails cast no shadows.
  * Past 4 fragments a pixel the k-buffer merges the farthest; the path tracer is exact.
  * The CPU reference has no scene, so `collidesWithScene` and SDF shape colliders are the GPU's alone; children spawn exactly only while their pool has room (past that, which parents' events win is the GPU's order).
  * Mesh particles are a frame behind; every trail emitter keeps the same number of places.
  * The heat haze is a screen-space bend: it can only show what the frame has. It is undone where the bent ray looks at something nearer than the haze. Reflections and the path tracer don't see it, and without MetalFX it needs the lens (it runs on post's input).
  * Metal 4 is untested (the M1 Max has no Metal 4 ray tracing); the builds (boxes and curves) go into the frame's own encoder there (`PrimitiveWork4`).

### VFX graphs

Every particle effect is a graph (`Sources/MetalRenderer/VFX`), as Unity's VFX Graph and Niagara have them: an effect is emitters, each four **contexts** of **blocks** run in order (Spawn: rate and bursts, or a parent's events; Initialize: shape, velocity, lifetime; Update: gravity, drag, curl noise, a field, a vortex, collisions; Output: billboard, mesh, trail or distortion, then size, colour, flipbook, orientation, lighting), and **operator nodes** wired into the blocks' pins (`VFXNodes.swift`: math and logic, vectors, the particle's inputs, per-particle random numbers, curves and gradients of up to 8 keys, noise and curl noise, a field's value, attributes). A scene places effects (`Scene.addEffect`) and names the colliders of its own their Collide blocks meet (`addParticleCollider`); one particle system runs them all.
* **Two tiers, one model.** An emitter whose blocks and pins all fit the fixed emitter is **lowered** to its descriptor (`VFXLowering.swift`) and runs the hand-written kernels: every built-in effect (`VFXLibrary.swift`: the particles scene's campfire, grinder, magic, rain and rubble; the showcase's embers, bubbles, dust and runes) renders as before. One that asks for more (a wired pin, a curve or gradient of other keys, an attribute, a Kill, a Trigger) gets **generated Metal** for what the fixed one can't do (`VFXProgram.swift`, `VFXCodegen.swift`): its birth, step and look as the fixed kernels have them, statement for statement, with the graph's expressions in their place. Its values are read from a parameter buffer, never written in as literals, so editing one needs no compile.
* **The VFX library.** A system with programs runs the step and pose kernels from a library of their own (`ShadersVFX.metal`: the pieces they need and `VFX_PROGRAMS` hooks in `Shaders/ParticleSim.metal`, with the generated code spliced after): compiled in the background the first time (1.2 s cold on the M1 Max), kept for the last 6 sources (`VFXCompiler.swift`). Until it is ready the system runs the fixed code, then replays from the start with it; benchmarks wait. Under fast math the compiler fuses the fixed emitters' statements a little differently there: in a system with programs they are the main library's to an ulp (397 of 440 motes bit for bit after 120 steps, the rest in their lifetime's last bit).
* **The CPU's interpreter** (`VFXInterpreter`, formerly ParticlesCPU) runs the same plans the Metal was written from: the tests check the generated code against it.
* **Kept as** `Assets/Effects/<name>.vfx.json` (`VFXStore.swift`; `METALRENDERER_EFFECTS=builtin` leaves them out), which replace the built-in effect of their name in every scene, or as Swift (`VFXBuilder.swift`: a block a call, as `VFXLibrary` is written; `VFXEffect.swiftSource` writes one).
* **Seeds and the pool.** Each emitter keeps its seed wherever it is placed (an effect looks the same in any scene); the built-in ones keep the places they had in their scenes' lists, and the pool is laid out by seed, so their particles sit in the slots they had.
* **The VFX stage** (`METALRENDERER_SCENE=vfxstage`, `Scene+Stage.swift`): effects lined up in a dark studio by name (`SceneSettings.stage.effects`). `VFXLibrary.fireworks` is the example graph: rockets climb on a trail; a Trigger Event while one slows past 1.5 m/s up bursts it into stars (its children on that condition), a Kill as it starts to fall; a star's colour is its rocket's (its spawn id over 8, through the golden ratio into a rainbow gradient), dimming as it burns out. `METALRENDERER_BENCH=vfx` and `vfxdemo` (the video) render it.
* **Checked:** `VFXTests`:
  * the particles scene's effects lower to the emitters it had before, byte for byte (every descriptor, the pool's layout, the colliders and fields: `LegacyEffects.swift` keeps the old definitions);
  * a graph with every kind of hook (a rate curve, a wired lifetime, an attribute, a wired gravity, a curl-noise force, a Kill, a Trigger for a child, a smooth size curve, a 4-key gradient) on the GPU against the interpreter: within 9.4e-6 m after 120 steps, the same lifetimes and attributes, the size and colour the pose writes;
  * a rate curve's births and the alive bound; JSON and Copy as Swift.

  The particles scene times the same as before (`ab.sh`, 3 alternating rounds against the build before graphs: 15.40 → 15.39 ms
  paused, 17.52 → 17.52 ms moving), and its frames and the showcase's match the old build's within what two runs of one
  build differ by (the GPU's atomics hand out pool slots in their own order, and each slot's light is averaged over frames).
* **What generated code costs.** `METALRENDERER_VFX_FORCE=library` runs a system in the VFX library though it has no
  programs; `=all` gives every emitter a program that does what its fixed emitter does (the same particles: 928 of 1,007
  bit for bit after 120 steps, the rest an ulp off; `VFXTests`). The particles scene, all 15 emitters generated, against
  the fixed code (M1 Max, `ab.sh`, 3 alternating rounds, whole frames with `METALRENDERER_BENCH_SPLIT=0`):

  | | Fixed | VFX library only | All generated |
  |---|---|---|---|
  | Paused at 5 s | 13.29 ms | 13.35 ms | 13.35 ms |
  | Moving | 15.52 ms | 15.59 ms | 15.62 ms |
  | Moving, 4x | 39.22 ms | 39.85 ms | 39.74 ms |
  | Step and pose (moving) | 0.12 ms | 0.13 ms | 0.20 ms |
  | Step and pose (moving, 4x) | 0.15 ms | 0.17 ms | 0.24 ms |

  The frame differences are within launch noise, except at 4x (+0.3 to +0.6 ms, the same sign each round). The generated
  step and pose take 0.08 ms more, as every value is a parameter buffer's read and size and colour a curve's and a
  gradient's walk. The compile is the larger cost: 6.1 s cold for 15 programs (0.6 s for the library alone, 1.2 s with
  fireworks' two), 6–43 ms once Metal's shader cache has the source.
* **Limits** (so far): the meshes', trails' and haze's size and colour are the fixed emitter's (a curve's ends, a gradient's ends and middle); a Sample Field node isn't known in Output; children don't read their parents' attributes; every child of a parent takes all its events (the fixed emitters' rule).

### The VFX editor

The VFX Editor (X or ⇧⌘E, a window of its own: `VFX/Editor/`) edits the effects' graphs while they run.
* **The canvas:** a dark grid with the effect's emitters as columns of their four contexts' blocks and its operator nodes,
  each header coloured by its family. Pins are coloured by type (float, vector, colour, bool) and the wires are curves.
  * Drag from an output to an input to wire them; drag a wired input to move its wire elsewhere or let it go.
  * A wire goes only into a pin that takes one and never makes a loop; a second wire into a pin replaces the first.
  * Drag a header to move a node or an emitter; drag on the grid to select a box (Shift adds).
  * Scroll pans, pinch or ⌘-scroll zooms, F frames the graph; a minimap shows where the view is.
  * Tab (or a right-click) opens a searchable list of nodes, or of blocks over a context; a context's + adds a block.
  * Delete removes the selection; ⌘C / ⌘V copy and paste nodes with the wires between them; ⌘Z undoes (a drag is one step).
* **The inspector:** the selected block's, node's or emitter's values, or, with nothing selected, the effect's own
  (its origin, emitters, fields and colliders). It has sliders, number fields, colour wells with a brightness past
  white, and curve and gradient editors of up to 8 keys: drag a key, double-click to add one, Option-click to remove one.
* **Edits run as they are made** (`VFX/VFXLive.swift`, `Renderer.editEffects`). The edited effects go to the scenes as a
  catalog's key (`SceneSettings.effects`), and the renderer takes the cheapest way:
  * a value (a slider, a key, a colour) is written into the running system's buffers, and the particles go on as they are;
  * a wire or a node needs new code: it compiles in the background while the old code runs, then is swapped in and
    replayed from the start;
  * a capacity, a renderer, shadows on or off, or an emitter more makes the scene again.
  * Every scene that places an effect of that name runs the edit: the VFX stage, the particles scene, the showcase.
    A scene's own copy of a built-in effect is moved from the edited one's origin to its place.
* **Effects:** New (a spray of sparks), Duplicate, rename, Delete; a built-in effect's edits can go back to it as built in.
  * Save writes `Assets/Effects/<name>.vfx.json`; Revert brings back the saved one.
  * Unsaved edits are kept as a draft between launches; Copy as Swift puts the effect on the clipboard as Swift.
  * Show on Stage puts the selected effect alone on the VFX stage, and the stage follows the selection.
* **The preview bar:**
  * Stage or In Scene (the particles scene or the showcase, for the built-in effects that they place).
  * The stage's backdrop: dark, a grey cyclorama, black, outdoor under the sun, night under the moon
    (`SceneSettings.stage.backdrop`, `Scene+Stage.swift`). On the stage the camera turns about the effects: drag orbits,
    scroll zooms, F frames them. The framing comes from where the CPU's interpreter sends their particles in 4 s.
  * Play and pause, back to the start, a step of 1/60 s, the speed (0.1× to 2×), and a timeline: dragging it scrubs the
    scene's clock, and going back replays the particles from the start.
  * Gizmos (`VFX/VFXGizmos.swift`, `Shaders/Gizmo.metal`): lines over the finished frame for the effect's spawn shapes
    and their axes, the fields and colliders its emitters use, and three arrows on the selected emitter. Dragging an
    arrow in the view moves that emitter's spawn shape along it, as a live edit (one undo step a drag).
    `METALRENDERER_GIZMOS=<effect>[/<emitter>]` draws them in benchmarks.
  * Stats: each emitter's particles alive against its capacity (from the GPU's counters), fixed or generated code, the
    particle passes' GPU times (timed while the stats show), and the last compile.
* **The status line** says where the effect runs (the stage, the scene, or not here), how many of its emitters run
  generated code, the compile and its time, a compile's error, and what the lowering left out.
* **Checked:**
  * `VFXEditorTests`: undo steps, edits reaching the scenes, the wiring rules and types, adding, deleting, copying and
    pasting, saving, reverting and Copy as Swift, which edits run in place, need code or make the scene again, and the
    layout (no two boxes overlap, every wire's ends have places). With `VFX_EDITOR_PNG=<folder>` it draws the window.
  * `METALRENDERER_BENCH=vfxedit`: on the GPU, a value edit runs in place (the same particles, brighter) and a wired
    edit's code is swapped in, matching the same graph made from scratch within run-to-run noise.
  * `METALRENDERER_VFX_SCRIPT=<folder>` drives the editor in the app, step by step, printing the renderer's report and
    saving the window.
  * `METALRENDERER_BENCH=vfxstage` renders the backdrops; `vfxstagedemo` is their video.

### The Material Designer

The Material Designer (O or ⇧⌘M, a window of its own: `MaterialGraph/Editor/`, the graphs in `MaterialGraph/`) makes
materials as node graphs, after Substance Designer: image nodes wired into each other, baked on the GPU, ending in
output nodes that name the renderer's channels (base colour, normal, roughness, metallic, ambient occlusion, height,
opacity, emissive).
* **Nodes** (`MatNodes.swift`, their kernels in `MaterialShaders/`):
  * noises: white, value, Perlin, fractal sum (fbm, ridged, turbulence, billow), cells (Worley: F1, F2, borders, a grey
    a cell, crystal), anisotropic, scratches, grunge, fibers (bent strands: straw, grass, bark fibre, twigs); every one
    tiles;
  * patterns: shapes (with a leaf and a grass blade), gradients, checker, bricks (height and a random grey a brick), waves, tile sampler;
  * adjustments: levels, curve, gradient map, HSL, invert, grayscale, histogram scan, posterize, RGBA split and merge;
  * blending: 16 blend modes with opacity and a mask, height blend;
  * filters: transform, mirror, warp, directional warp, blur, directional blur, slope blur, edge detect;
  * height and normal: normal from height, normal combine, ambient occlusion from height, curvature;
  * advanced: distance (jump flooding), bevel, flood fill (a random grey, a gradient, the centre and size of each
    shape), auto levels, the pixel processor (a function of the pixel as math nodes, edited on the same canvas) and
    Code (Metal, with its compiler's errors on the node);
  * other graphs as subgraphs: their input and output nodes are the node's pins, their exposed parameters its own.
* **Every node is an image of its own size and precision** (inherited from its first input or the graph, relative ½ to
  ×4, or 256 to 4096 pixels; 8-bit, 16-bit float or 32-bit float; grey or colour, colour following what is wired).
* **The engine** (`MatEngine`) bakes a node a kernel (several passes for blurs, distances and flood fills) on a queue of
  its own, and keeps each node's images by a hash of what made it: an edit bakes only the nodes it reaches (an edit of
  a value at 1024 px takes a few milliseconds), and undo finds the images it had. The renderer's textures are packed
  from the outputs (sRGB base colour and emissive, occlusion-roughness-metallic, normal, 16-bit height, opacity),
  mipmapped.
* **The window:** the toolbar (the graph, New, Duplicate, Rename, Save, Revert, Export as PNG 8 or 16-bit or EXR, Copy
  as Swift, the workshop's shapes and backdrop, Pick), the node library, the canvas (the VFX editor's: thumbnails on
  every node, size and precision on its header, Tab to add, a right-click for the menu, double-click a pixel processor
  to edit its function), the 2D view (a node's image, pinned or the focused one's: tiled, a channel, exposure), the 3D
  preview (a sphere, cube, cylinder or plane, lit, with parallax and opacity; drag turns it) and the inspector
  (parameters, each one exposable as the graph's input; with nothing selected the graph's size, precision, seed and how
  the renderer uses it). Edits are one undo step each (a drag one), kept as a draft until saved.
* **In the renderer** (`Scene+Procedural.swift`, `MaterialBake.swift`): a procedural material's six texture slots are
  filled with its graph's bake, and filled again in place as it is edited (`SceneSettings.materials`, a catalog's
  key; `Renderer.editMaterials`). What the material record has no room for is an extras buffer, compiled in only for
  scenes that have such materials (`MATERIAL_EXTRAS`): a UV scale, parallax occlusion mapping from the height (camera
  rays), occlusion from the ORM texture's red. Opacity cuts holes (`OPACITY`): those instances aren't opaque, the ray
  queries alpha-test them.
* **Displacement** (Displacement, Midlevel and Detail in the inspector; `Scene+Displacement.swift`,
  `MeshSubdivider.swift`, `MaterialShaders/MatDisplace.metal`): the height moves the geometry, so silhouettes,
  shadows and contacts are bumped, not only the shading. Every mesh the material is on is copied, subdivided until no
  edge is longer than the detail (1M triangles a mesh, 4M a scene at most), and its vertices are moved along the
  surface's normal by the height (the midlevel stays put) each time the bake comes; then their acceleration
  structures are built again. Vertices at one point (a hard edge's, a UV seam's) move together, so the surface stays
  closed. Normals stay the surface's (the normal map has the height's slopes), and parallax is off on displaced
  meshes. An edit of the amount (within twice what the scene was made with) moves the vertices in place; switching
  it on or off, or another detail, makes the scene again. The embedded 3D preview displaces its shape too. Not
  displaced: plants, SDF shapes, deforming or streamed meshes, meshes of several materials, the open world (they keep
  parallax). Cobblestone, Red Bricks, Bark and Moss and Sci-fi Panels displace.
* **The material workshop** (`METALRENDERER_SCENE=materials`, `Scene+Materials.swift`): the graph on a sphere, a cube, a
  cylinder and a tile, or on a standing card and a tile on the ground (a cut-out: a plant, a decal), in a studio,
  outdoors or in the dark, path traced (`mgraph=`, `mlayout=`, `mbackdrop=`).
* **Click-to-pick** (Pick, then a click in the view; `Shaders/Pick.metal`): the material under the click, which Assign
  gives the shown graph. Assignments are per scene (its kind, and its seed or model), saved in
  `Assets/Materials/assignments.json`; the scene is made again with that material procedural (a mesh without UVs gets
  planar ones, a tile a metre). Not the open world's tiles.
* **As code** ("Run as code in the shading"; `MatShaderCode.swift`): a graph of nodes that read their inputs at a few
  places (no blurs, distances, flood fills, occlusion, bitmaps), within a budget, runs in the shading instead of being
  sampled: its nodes become Metal functions spliced into the shaders (`Shaders/Procedural.metal`, `PROCEDURAL_CODE`),
  its parameters a buffer (a value's edit is a write; a structural edit compiles the shaders again). The Marble
  starter runs so. Height (for parallax) and opacity still come from its bake.
* **Starters** (`MaterialLibrary.swift`): Red Bricks, Cobblestone, Rusted Paint, Brushed Steel, Scratched Copper,
  Perforated Metal (opacity), Oak Planks, Bark and Moss, Sci-fi Panels (emissive), Marble (as code); Mireland's; and the scans.
* **Mireland** (`MaterialLibrary+Mireland.swift`): the eleven swamp materials of the Substance 3D Assets collection
  "Welcome to Mireland" (Sherif Dawoud), made again as our own graphs by eye from its previews: Swamp Mud, Gnarly
  Bark, Birch Bark, Loose Dirt, Dead Grass, Swamp Ground (black water, duckweed, twigs), and five cut out: Mud Cracks
  and Mud Puddle (decals), Leaves (fallen, scattered), Grass Blades and Plant (cards; their shapes are Code nodes).
  The Mireland scene (`METALRENDERER_SCENE=mireland`, `Scene+Mireland.swift`, benchmark `-m mireland`) is a misty
  swamp made of them all: mud ground sinking under the water, ragged patches of dirt and dead grass, crusts, puddles
  and leaves on it, bare birches and gnarly old trunks (displaced, the rest keeping parallax: `undisplacedMaterials`),
  grass and plant cards along the water's edge, a low sun through ground mist; `seed=` places it. Saved graphs are
  `Assets/Materials/<name>.mat.json` (`METALRENDERER_MATERIALS=builtin|<folder>`).
* **Scans** (`ScanMaterial.swift`, `MaterialLibrary+Scans.swift`): photo-scanned materials as Bitmap nodes over their
  maps in `Assets/Textures/<set>/` (Git LFS). Built in: Rock Wall 17 (Poly Haven, 4K, 1.8 m a repeat, displaced).
  **Graph ▸ Import Scanned Material…** takes a download (a Poly Haven or ambientCG .zip, or its folder), finds its maps
  by their names (`_diff_`, `_nor_gl_`/`_nor_dx_`, `_rough_`, `_disp_`, `_ao_`, `_arm_`, `_metal_`; `_Color`,
  `_NormalGL`, `_Roughness`, `_Displacement`, `_AmbientOcclusion`, `_Opacity`…), asks its name and the side of one
  repeat in metres (Poly Haven's page: "Dimensions"), copies the maps into `Assets/Textures/<name>/` (an EXR becomes a
  16-bit PNG; `EXRImage` reads the DWA compression macOS can't) and saves the graph. What a download lacks comes from
  its height: the normal, the occlusion. The `.blend` is not read.
* **Checked:** `MaterialDisplacementTests` (subdivision to the detail, the cap, groups across hard edges, the
  kernel's surface staying closed, the workshop's displaced copies), `MaterialGraphTests` (the JSON, the plan: order, types, sizes, precision, hashes, subgraphs, functions,
  shader code), `MaterialEngineTests` (every node bakes; blend modes, normals, blur, tiling, the cache, distance,
  flood fill, pixel processors, export against the CPU or brute force), `MaterialEditorTests` (the editor's model,
  assignments; `MATERIAL_EDITOR_PNG=<folder>` draws the window); `METALRENDERER_BENCH=materials` renders every starter
  in the workshop, `matedit` an edit in place, assignments in the sun courtyard, and the marble as code and baked.
* **Not done:** opacity on meshes without UVs; SDF shapes (triplanar, no
  normal maps); Metal 4 (written, not tried: the M1 Max has no Metal 4 ray tracing).

### The Material Painter

The Material Painter (V or ⇧⌘P, a window of its own: `Painter/Editor/`, the engine in `Painter/`) paints materials
onto an object, after Substance Painter: a stack of layers, each a fill (values, or a Material Designer graph's bake
projected onto it, triplanar or by UV) or what a brush put there, channel by channel (colour, roughness, metallic,
height, emissive, opacity), through masks, into a texture set of its own (1K, 2K or 4K).
* **What can be painted:** any object picked in the view (Pick object; a mesh of its own: not virtual geometry, a plant,
  an SDF shape or the open world's tiles), glTF models, the character creator's people (in their bind pose: the paint
  follows the skinning), and the painter workshop's object (`METALRENDERER_SCENE=painter`, `,psubject=sphere|cube|
  cylinder|plane|character|model,pmodel=demon`): a shape, the base character, or a model's largest part, on a plinth.
* **Its UVs** (`UVCheck`, `UVUnwrap`, `UVPack`): the mesh's own, if each point of it has a texel of its own; otherwise
  the painter's unwrap, written here: charts grown from the largest triangles while they face within a cone and
  never across a crease, small ones merged (across creases too), each flattened by LSCM (a conjugate gradient; its
  projection on its plane if it folds, and split in two if that folds or overlaps), turned to its smallest rectangle
  and cut in two where it is long or mostly empty in it (an arm, a ring: the halves keep their layout), then packed
  by its outline with gutters (a horizon per column of half a gutter: each chart, largest first, in the quarter turn and place
  where it rests lowest and leaves least room under it; a notch takes another's bump). The corners' UVs (three a triangle) follow the meshes' own on the GPU: nothing is split
  (`Scene+Painted.swift`, the painted materials' extras say where they start).
* **Painting** (`PainterSession`, `MaterialShaders/Paint.metal`): every texel knows its triangle and barycentrics (a
  UV-space pass, dilated into the gutters), so a dab is texels whose point, as the object is now, shows under the
  brush on the screen (the render's own surface at that pixel: hidden texels aren't painted, and strokes cross seams).
  Brush: size, hardness, opacity, flow, spacing, pen pressure, stamps (built-in, jittered, following the stroke),
  symmetry along X, Y or Z, a stencil (a picture or a graph) painted through, an eraser; fills of the whole object, a
  UV island, a polygon or a material. Only the tiles a stroke touches are composited again, and their mip levels made
  again (2K, ten dabs a frame: 1.4 ms on an M1 Max); undo keeps its tiles.
* **Smart masks** (`PaintBake`, `MaterialShaders/PaintBake.metal`): the object's curvature (its vertices' and its
  creases', convex and concave), ambient occlusion and thickness (Metal RT against the object alone), position and
  normal; generators of edge wear, dirt in cavities, dust on top, rust and leaks from them (amount, contrast, scale,
  seed); a graph mask (the Material Designer's Mesh Map node reads them); smart materials (`SmartMaterial`: Worn
  Painted Metal, Rusty Iron, Dusty Plastic, Old Wood, Grimy Concrete, and saved ones). The mesh maps are baked off the
  render thread (in bands of rows, on a queue of their own) when a layer first has a generated mask; the masks too
  (a mask at a time a layer, the last one shown until the next is made).
* **Paint mode** (Paint or Tab in the window): left drag paints in the main view, right drag or Option-drag orbits the
  object, scroll zooms, [ ] the brush's size, Escape leaves; a ring shows the brush on the surface; the scene's
  animation holds still meanwhile. Shift-V walks.
* **Saving:** `Assets/Painter/<name>.painter/` (`document.json`, the layers' pixels as 16-bit PNGs, the finished set),
  the scenes' paint in `Assets/Painter/assignments.json` (`METALRENDERER_PAINTER=none|<folder>`); Export writes the set
  (PNG 8 or 16-bit, EXR; with the mesh maps) and the unwrapped mesh as GLB.
* **Checked:** `PainterUnwrapTests` (no fold, no overlap, gutters, area kept, deterministic), `PainterTests` (the
  painted scene, assignments, documents, dabs, the GLB read back, a composite and a stroke with undo on the GPU, the
  window's undo); `METALRENDERER_BENCH=painter` (each object's layout under bricks), `paintersmart` (the smart
  materials), `painterstrokes` (strokes, symmetry, stamps, the eraser, a mask, an island fill: scripted paint mode);
  `METALRENDERER_PAINTER_EXPORT=<folder>` writes each set as it is first composited.
* **Not done:** the window and paint mode were never used by hand (offscreen and tests only); the unwrap's charts fill
  three fifths of the square for a character, two fifths for a hard-edged model of many small charts, two thirds for a
  box; paint is on a character's
  bind pose (a DNA edit that changes its mesh drops it); painted objects aren't displaced; Metal 4 untried.

### The Modeller

A Blender-like modelling and sculpting editor in a window of its own: **Shift-M** in the main view, **Shift-Cmd-L**, or
*Edit Mesh in Modeller* in the app menu (it opens the main view's selected object). The window is laid out as
Blender's, in its dark theme: the top bar (File, Edit, the Layout / Modeling / Sculpting / UV Editing workspaces), the
3D view's header (mode, select modes, View / Select / Add / Mesh menus, pivot, proportional editing, overlays, X-ray,
the four shading modes) and tool settings, the toolbar (T), the sidebar (N), the navigation gizmo, the Outliner, the
Properties (Object, Modifiers, Material, Data) and the status bar with the mouse's hints and the scene's statistics.

* **Keys are Blender's** (Ctrl for tool shortcuts, Cmd for the app's: Cmd-Z, Shift-Cmd-Z, Cmd-S). Tab edit mode,
  Ctrl-Tab the mode menu; 1 2 3 select modes; A, Alt-A, Ctrl-I; B box, C circle; click, Shift-click, Alt-click loops
  (Ctrl-Alt rings), L and Ctrl-L linked; G R S with X Y Z (twice: local; Shift: the plane), typed values and Tab, Ctrl
  snaps, Shift slows, O proportional editing; E extrude, I inset, Ctrl-B bevel (Shift: vertices), Ctrl-R loop cut and
  slide, G G edge slide (Shift-V: vertex slide), K knife, F fill, J connect, M merge, X / Delete, P separate, Y split,
  Shift-D duplicate, H / Alt-H, Shift-N, Alt-N, Ctrl-E / Ctrl-F / Ctrl-V menus, U unwrap, Ctrl-T / Alt-J; Bridge Edge
  Loops (Edge menu) and Spin (Edge and Extrude menus: round the 3D cursor, the mouse the angle, the wheel the steps);
  object mode Shift-A, Ctrl-J, Ctrl-A, Ctrl-1…5 (a Subdivision Surface), Alt-G / R / S; the numpad's views, Home,
  numpad . and Shift-C; F3 searches every operator the mode's menus have. Blender's axes: Z is up (the engine's Y), so
  G Z moves up. The knife's points inside a face are vertices there; a cut that ends inside a face goes on to its
  nearest corner.
* **Mouse, trackpad, pen**: middle drag orbits (Shift pans, Ctrl zooms), the wheel zooms; on a trackpad two fingers
  orbit (Shift pans, Ctrl zooms) and a pinch zooms; Edit › Emulate 3 Button Mouse makes Option-drag orbit (loop select
  is then a double-click); Emulate Numpad for keyboards without one. A pen's pressure sets the brush's strength (and
  its radius, if asked).
* **Shading**: Solid (studio light, material, object, single or random colours, backface culling), Material Preview
  (eight MatCaps made in code), Wireframe, X-ray, and **Rendered**: a second engine renderer, path traced with the
  engine's GI on a studio stage, drawn into the viewport's place (the editing still works through it). It starts from
  the app's default settings, not the main view's last session, and from the Modeller's view.
* **Sculpt mode** (the Sculpting workspace, or Ctrl-Tab): Draw, Clay Strips, Inflate, Smooth, Grab, Crease, Flatten,
  Pinch, Mask and Draw Face Sets, with X / Y / Z symmetry, falloff curves, autosmooth, Ctrl to invert, Shift to smooth,
  F / Shift-F radius and strength, [ ]; masks (Ctrl-I, Alt-M, grow, shrink), face sets (from the mask, by loose parts,
  H isolates, Alt-H shows all); **multires** levels (Modifiers › Multiresolution: Subdivide, Delete Higher, Apply Base;
  sculpt any level, the finer ones keep their detail), **dynamic topology** (Ctrl-D, detail in pixels) and **voxel
  remesh** (Ctrl-R, R sets the voxel size).
* **Modifiers**: Mirror, Array, Solidify, Subdivision Surface (Catmull-Clark, creases), Bevel, Boolean (exact BSP, or
  voxel for big or open meshes), Triangulate, Weld; each with viewport, render and edit-mode toggles, Apply, moving
  and deleting; evaluated once per change (the stack keeps every stage's result).
* **UVs and materials**: seams (Ctrl-E), Unwrap along them or Smart UV Project (the Material Painter's least-squares
  conformal unwrap and outline packing), a UV view in Properties › Data; material slots with PBR values, Assign /
  Select / Deselect in edit mode.
* **Files**: Cmd-S saves the model to the asset library, `Assets/Models/<slug>.mrmesh` (or `METALRENDERER_MODELS`):
  the editable document and, beside it, the evaluated triangles a scene draws. Scenes place it as a scene file's
  `mesh:<slug>` object (File › Place in Scene); an object opened from the main view is replaced there by the saved
  model (a placed object takes the asset; a builder's object gets the model placed where it stands). File › Import
  takes OBJ (with its .mtl) and glTF/GLB, Export writes OBJ or GLB with the modifiers applied.

How it is made: `Sources/Modeling` holds the mesh (`EditMesh`: polygons over shared vertices as flat arrays, Blender's
`Mesh` layout, an operation remaking it through a `Draft` that brings every edge's marks back by its vertices), the
operations, the transform maths, the modifiers, the sculpt mesh (`SculptMesh`: triangles laid out by a tree whose
leaves own contiguous ranges of vertices, so a dab's brushes run per leaf on every core and the viewport copies only
the leaves a dab touched), multires, dynamic topology (in place: the triangles under the brush refined and written
back into their leaves' room, a leaf that outgrows it moved to the end of the arrays or split, only the lists of the
vertices round the change made again; a stroke's undo keeps just the leaves it changed), voxel remeshing (surface nets over a distance field), UVs, the
files, and the viewport's own raster renderer (`Sources/Modeling/Shaders/Viewport.metal`: reverse Z, 4× MSAA, depth-
tested overlays, an id pass for picking and the selection outline). The window is `Sources/Editors/Modeling`; the
engine's part (`mesh:` assets, the Rendered stage, the selection as a model) is `Sources/MetalRenderer/Modeling`.
Tests: `ModelingMeshTests`, `ModelingIOTests`, `ModelingOpsTests`, `ModelingTransformTests`, `ModelingModifierTests`,
`ModelingSculptTests`, `ModelingDynTopoTests`, `ModelingViewportTests` and `ModelingEditorTests` (the window driven by keys and clicks,
headless; `MODELING_PNG=<folder>` writes its pictures); `ModelingSculptPerfTests` times sculpting at 2M triangles
(`MODELING_PERF=1`, in release); `ModelingScriptTests` the scripted Modeller. `METALRENDERER_SCENE=modelingstage
METALRENDERER_MODEL=<asset or primitive>` renders the Rendered view's stage offscreen. A running app's Modeller can be
driven and pictured offscreen through its socket, the MCP server's `modeller` tool or a script
([Scripts](#scripts), "The Modeller, scripted").

Sculpting at 2.0M triangles (1.0M vertices), M1 Max, release:

| Step | Time |
|---|---|
| The sculpt mesh's tree and tables (entering sculpt mode) | 380 ms |
| Draw dab over ~96k vertices, mirrored on X | 4.4 ms |
| Draw dab over ~14k vertices, mirrored | 1.1 ms |
| Smooth dab over ~14k vertices, mirrored | 1.3 ms |
| The viewport's copy of a big dab's 550 leaves | 1.2 ms |
| A viewport frame at 2880×1800 (MatCap), GPU | 2.3 ms |
| The shape back into the mesh (leaving sculpt mode) | 9 ms |

Dynamic topology on the same sphere, per mouse event (a dab, its refinement on both sides of the X mirror, the
viewport's copy), detail 0.0025 against the mesh's edges of ~0.005 (so the brush splits what it touches):

| Brush radius | 2.0M triangles | 127k triangles |
|---|---|---|
| 6× the detail | 2.2 ms | 2.0 ms |
| 20× the detail | 6.5 ms | 6.0 ms |
| 48× the detail | 23 ms | 20 ms |

The same on both meshes: the work is what the brush touches, not the mesh (before, every event rebuilt the whole
sculpt mesh, ~400 ms at 2M). A stroke's first event is slower (the leaves it first touches have no room yet and
move: up to ~18 ms at 20×); undoing a stroke takes 3–7 ms; packing what strokes leave behind (at a stroke's start,
when there's enough of it) ~100 ms at 2M.

The brushes' per-vertex loops, the normals and the viewport's copy are in `Tools/perf/hot-functions.txt` (clean).

### Procedural modelling

Houdini's way of modelling, in the Modeller's **Procedural** workspace (the fifth tab): an object's mesh is what a
network of nodes makes, and every node can be changed at any time. The tab is laid out as Houdini's Build desktop, in
its look: the viewport (or the **Geometry Spreadsheet**) on the left; the **parameter pane** over the **network view**
on the right.

#### Building a mesh in Swift

Use `ProcMeshBuilder` from `import Procedural` in a Swift script. A part is a handle to a named operation. Calling
`then` adds the next operation, and using the same handle twice makes two branches. For example, this pair of blocks
stays edge-to-edge when you change the width:

```swift
let mesh = ProcMeshBuilder()
try mesh.control("width", value: .float(1), span: 0.2...3)
let block = try mesh.node(.box, named: "block")
    .expression("sizex", #"ch("../width")"#)
let neighbour = try block.then(.transform, named: "neighbour")
    .expression("tx", #"ch("../block/sizex")"#)
let pair = try mesh.node(.merge, named: "pair", inputs: [block, neighbour])
let graph = try mesh.build(output: pair)
```

`build(output:)` returns an editable `ProcGraph` snapshot. To revise an earlier step in Swift, call `set` or
`expression` on its handle and build again. To change a saved instance, adjust an exposed control in the Object
inspector. The cooker reuses unaffected branches. Use a Group Create node before a merge to keep a part selectable
by name in later operations.

For a drilled plate, use scalar controls directly as dimensions. Both expressions are evaluated whenever the graph cooks.

```swift
let mesh = ProcMeshBuilder()
let thickness = try mesh.scalar("thickness", default: 0.35, span: 0.1...0.8)
let diameter = try mesh.scalar("bore_diameter", default: 0.55, span: 0.2...1)
let plate = try mesh.box("plate", width: 2, height: thickness, depth: 1.4)
let bore = try mesh.cylinder("bore", radius: diameter / 2, height: thickness + 0.2)
let drilled = try plate.subtracting(bore, named: "drill_plate")

try thickness.set(0.6)
try diameter.set(0.8)
let graph = try mesh.build(output: drilled)
```

Use `merge(named:)` to collect parts in source order, including parts yielded by `for` and `if`.
The [fence recipe](Tests/MetalRendererTests/Procedural/ProceduralAssetTests.swift) resamples one path for posts
and sweeps two offset copies of the original path for rails. Changing `spacing` on a placed fence
(for example, `proc:fence?spacing=0.75`) redistributes the posts. Editing the path moves all three branches.
Regenerate the fence with `PROCEDURAL_DEMO=fence Tools/build.sh test --filter ProceduralAssetTests/testWriteDemo`.

The [BotConcept blueprint](Assets/Characters/BotConcept/bot-dimensions.json) supplies the robot's neutral
sections, assembly registration and joint centers. The [elevation profiles](Assets/Characters/BotConcept/blockout-elevations.json)
locate its exterior edges in the front and side drawings. `ProcMeshBuilder.loft(_:sections:capped:)` joins
corresponding points around successive sections. Start every section at the same landmark and wind it
counterclockwise looking from the last section toward the first. Select **BotConcept blockout** in
**Procedural showcase** to inspect the result. Its **height** control scales the shells and joint centers together.

For a close-up, turn on **headOnly** in **Object Inspector** (⌥⌘I) and press **F** to frame the
selection. Drag **headExplode** from 0 to 1 to lift the crown, pull the visor and sensor bar
forward and slide the temple fittings outward along their shafts. Return it to 0 for the installed
assembly. **headTurn** and **neckTilt** also work in the isolated view. The head includes all
15 definitions from the part schedule, with paired pieces mirrored on their common head pivot.
The visible light follows the curved stripe in the registered front and side drawings. Its slot
rises toward each temple, and the crown lip follows the drawn brow above it. The four optics
behind the visor stay at their dimensioned height of 1684 mm. The internal mounting tabs use
the dimensioned crown-to-visor interface.
The front of the collar skirt sits 2 mm above the installed shoulder deck. Its rear edge
reaches the lower mounting height from the part schedule.

Select the robot and open **Object Inspector** (⌥⌘I). Starting from neutral, drag **leftPinch** or
**rightGrasp** from 0 to 1 to follow a measured gesture. Each side also exposes elbow, wrist, hip,
knee, ankle and toe angles, three flexion angles per digit, and thumb opposition. The following
Swift pose bends the left elbow, turns one finger segment, and closes the other hand.

```swift
let graph = try asset.botConceptPose(
    [.limb(.left, .elbow): 70, .finger(.left, .index, .second): 40],
    hands: [.right: .init(.grasp, progress: 1)])
```

Zero all manual finger angles and start with both gesture sliders at zero to reproduce the hand
fixtures. The checker follows one gesture at a time. Independent angles can reach intersecting
poses, including when all finger joints are set to their maxima. The toe-off floor fixture fixes
the forefoot and lifts the heel. The inspector's toe control turns the toe relative to the foot.

To regenerate the asset and check its front and side silhouettes, run the following from the repository root.
The drawing checker uses Python with NumPy and Pillow.

```sh
mkdir -p /tmp/botconcept-blockout
PROCEDURAL_DEMO=botconcept-blockout BOTCONCEPT_MESH=/tmp/botconcept-blockout/mesh.json \
  Tools/build.sh test --filter BotConceptBlockoutTests
python3 Tools/characters/check_botconcept.py --mesh /tmp/botconcept-blockout/mesh.json \
  --blueprint Assets/Characters/BotConcept/bot-dimensions.json --out /tmp/botconcept-blockout --require-pass
python3 Tools/characters/check_botconcept_head.py --mesh /tmp/botconcept-blockout/mesh.json \
  --blueprint Assets/Characters/BotConcept/bot-dimensions.json --out /tmp/botconcept-blockout/head
```

Use the same neutral mesh to check joint travel and grip contacts. The motion checker builds its
triangle-distance helper with a C++17 compiler. It bounds external shell separation between sampled
positions and records the physical bearing seats at the sampled positions. The second checker
measures fingertip contact and clearance against a 35 mm diameter cylinder.

```sh
python3 Tools/characters/check_botconcept_motion.py --mesh /tmp/botconcept-blockout/mesh.json \
  --out /tmp/botconcept-blockout/motion.json --require-pass
python3 Tools/characters/check_botconcept_hand.py --mesh /tmp/botconcept-blockout/mesh.json \
  --preset-angles Assets/Characters/BotConcept/hand-poses.json \
  --out /tmp/botconcept-blockout/contacts.json --require-pass
```

[Scripts/build-mesh.swift](Scripts/build-mesh.swift) contains three complete recipes. Run them from the repository
root with the headless dev build:

```sh
Tools/build.sh
for recipe in character human solid; do
    METALRENDERER_BENCH=script METALRENDERER_SCRIPT=Scripts/build-mesh.swift \
        METALRENDERER_SCRIPT_ARGS="$recipe" .build-dev/debug/MetalRenderer
done
```

The script writes the assets in `Assets/Procedural`. In the Modeller's Procedural workspace, add one to a
network from **Tab → Procedural Assets** and click the new node's blue display flag.
Try widening `shoulder_width` to move the service robot's shoulders and arms, or changing
`bore_diameter` to resize the hole through the plate. A scene can
also place a variation directly, for example `proc:builder-solid?thickness=0.6&bore_diameter=0.8`.

#### Changing a robot's proportions

Both robots ship in the Procedural Assets menu. For **builder-character**, the compact service robot,
the Swift recipe accepts `try serviceRobot(shoulderWidth: 1.0, legLength: 1.15)`. These dimensions are
in metres and remain editable as `shoulder_width` and `leg_length` on a saved instance. Widening the
torso carries the shoulder assemblies outward. Lengthening the legs stretches the pistons between the
ankles, knees and hips, carrying the torso upward while the boots stay on the ground.

**builder-human** is the articulated humanoid robot.
Its eleven proportion controls are multipliers with a default of `1.0`. For example, set `upper_arm_length`
to `1.25` to extend both upper arms by 25% along the rest pose's X axis. The elbow hubs move outward, carrying
the forearms, wrists and fingers. Adjust `forearm_length` next to change the elbow-to-wrist distance independently.
`thigh_length` and `shin_length` work similarly for the legs. **Plant Feet** on the Robot Body node keeps the
lowest point on the floor. A scene can also place `proc:builder-human?upper_arm_length=1.25&shin_length=1.15`.

In Swift, assemble a limb from its root outward. Attach the forearm at the elbow and the hand at the wrist.
On the leg, the shin starts at the knee and the foot starts at the ankle. These shared multipliers supply the defaults for both sides.

```swift
import Procedural

let builder = ProcMeshBuilder()
let body = try builder.humanoidRobot { robot in
    robot.upperArm = .init(length: 1.2)
        .attaching(forearm: .init(length: 0.9))
        .attaching(hand: .init(size: 1.1))
    robot.thigh = .init(length: 1.15)
        .attaching(shin: .init(length: 1.05))
        .attaching(foot: .init(size: 1.2))
}
let asset = try ProcAsset(name: "Humanoid", graph: builder.build(output: body))

let mesh = try asset.cookHumanoid { robot in
    robot.upperArm.forearm.hand.size = 0.95
    robot.thigh.shin.length = 1.25
}.rendered
```

Use `left` or `right` to edit one side of this robot. Side names follow the robot's own left and right.
For example, this variation lengthens the right elbow-to-wrist segment by 30% relative to its rest length
and scales the hand and fingers around the new wrist.

```swift
let variant = try asset.cookHumanoid { robot in
    robot.right.upperArm.forearm.length = 1.30
    robot.right.upperArm.forearm.hand.size = 1.25
}.rendered
```

The same paths work inside `builder.humanoidRobot` when authoring an asset. Use `robot.left.thigh`
or `robot.right.thigh` for leg attachments. Each side inherits the shared measurements until you override
an individual field. Set that field to its current shared value to make it inherit again.

Each child follows its parent's endpoint. Lengthening a shin carries the ankle and foot with it, and **Plant Feet**
places the resized robot back on the floor. The pelvis also connects the torso and thighs. For example,
`robot.pelvis.torso.neck.head.size` sets the head size, and `robot.pelvis.torso.shoulders.width` sets the shoulder width.
`robot.upperArm` and `robot.thigh` give direct access to the same limbs in that hierarchy.

Inside the asset, **Human Rest Skeleton** reads the character kit from `Assets/Characters`. Each Attribute Create
node changes the `scale` of one named joint group. **Robot Body** resolves the new joint positions from hips to
extremities and builds mechanical parts between them. Its geometry spreadsheet exposes each face's assembly
in the primitive `part` attribute and final joint positions in detail attributes such as `joint_LeftHand`.

#### Working with the network

- **Networks.** *New Network* gives the active object one (a box), *Add Procedural Object* a new object (`geo1`) with
  one. Nodes flow top to bottom: inputs on top, the output below, a click on the right end's blue strip sets the
  **display** flag (what the object shows; Option-click: render), the pink strip **template** (drawn as grey wires
  beside it), the left end's yellow strip **bypass**. **Tab** opens the node menu: the new node is wired below the
  selected one and displayed. Drag from an output to an input to wire; Delete wires around what it removes; copy and
  paste; **L** lays out, **R**/**B**/**T** set the current node's flags, **I** its info (counts, attributes, groups,
  cook time). Errors and warnings show as badges; every edit is one undo step of the Modeller's.
- **Geometry** is Houdini's: points, vertices, primitives (polygons and polylines) and the detail, each with attributes
  of any name and type (`P`, `N`, `Cd`, `uv`, `pscale`, `orient`, your own) and groups. Group fields take Houdini's
  patterns: `name`, `side*`, `0-9:2`, `@P.y>0.5`, `* ^top`.
- **Nodes** (`Sources/Procedural/Nodes`, 55 kinds): Box, Grid, Sphere, Tube, Torus, Circle, Line, Add, File (a model
  asset or another object); Transform, Merge, Copy and Transform, Mirror; PolyExtrude, Subdivide, Boolean, PolyBevel,
  PolyReduce, Divide, Fuse, Clean, Facet, Normal, Reverse, Smooth, Thicken, UV Unwrap; Attribute Create / Delete /
  Rename / Randomize / Noise / Promote / Transfer, Color, Measure, Connectivity, Sort; Group Create, Blast; Scatter,
  Copy to Points, Ray, Point Jitter, Voronoi Fracture; Curve, Resample, Sweep, Revolve, PolyWire, Carve, Ends,
  L-System; Null, Output, Switch, **Attribute Wrangle**, Block Begin / Block End (**For-Each** over pieces, points or a
  count, merging or feeding back). Nodes that run the Modeller's own operations (subdivision, booleans, bevels) give
  the result the input's other attributes from the nearest elements.
- **Attribute Wrangle** runs Swift over every point (primitive, vertex, the detail) on every core, with VEX's
  bindings: `@P.y += sin(@P.x * 4) * 0.1`, `f@mass = rand(@ptnum)`, `v@Cd = SIMD3(1, 0, 0)`, `i@near = nearpoint(1,
  @P)`, `addpoint`, `removeprim` …; `rand`, `noise`, `curlnoise`, `fit`, `lerp` besides simd's. It compiles with the
  build's modules (Xcode's tools needed) into a bundle kept in `~/Library/Caches/MetalRenderer/wrangles` by its
  source: the first compile of a session warms Swift's module cache (about 8 s), a new snippet after that takes well
  under a second, one seen before nothing.
- **Expressions** (Houdini's hscript, `Sources/Procedural/Expr`). Type anything that isn't a number into a number
  field and it becomes that channel's expression: the field turns green and shows its value (red, with the message,
  when it fails); clicking it shows the text. A channel is a parameter (`seed`), or a vector's component (`tx`,
  `sizey`). `ch("sizex")` reads this node's channel, `ch("../box1/sizex")` another node's, `ch("../seed")` the asset's
  promoted parameter (an instance's value). `$F`, `$T` read the frame (the timeline's, with play at 24 a second; a
  placed asset plays its frames, or `proc:<slug>?frame=12` pins one); `$NPT`, `$CEX`, `$XMIN`, `$SIZEX` and
  `npoints(0)`, `bbox(0, D_YMAX)`, `centroid(0, D_X)`, `point(0, "P", 3, 1)`, `detail(0, "iteration", 0)` read the
  node's inputs (or a node by path, `npoints("../box1")`). Functions: `fit`, `fit01`, `clamp`, `lerp`, `smooth`, `rand`,
  `noise`, `if`, `min`, `max`, `pow`, `sqrt`, `abs`, `floor`, `round`, `sin` … (degrees, as hscript's), `opdigits(".")`.
  Per element, where Houdini evaluates per element (Attribute Create's Value, Group Create's *Keep by Expression*,
  Sort by expression): `$PT`, `$PR`, `$TX`, `@P.y`, `@Cd.r`, any `@attr`. Text fields expand `` `expr` ``, `$OS` and
  `$F` (`piece$F`). Right-click a parameter: *Delete Channels* (keeping the last value), *Copy Parameter*, *Paste
  Relative References* (`ch()` of the copied one). An expression compiles once per cook: what doesn't vary is folded to
  a number then, what does runs as flat code over a stack of floats on every core (1M points by
  `@P.z * 2 + sin($PT)`: 4.7 ms, as the three-attribute wrangle's 4.2). A node's key holds its expressions and what they read (the frame only if it is read,
  the channels it reads), so a new frame recooks only what reads it.
- **Keyframes** (`Graph/ProcCurve.swift`). Option-click a parameter's label (or right-click ▸ *Set Key*) to key its
  channels on the frame; a keyed field is amber (brighter on a key), and a value typed, slid or scrubbed into it keys
  that frame (auto-key). Between keys: *Spline* (Houdini's bezier with automatic slopes, flat at a peak, never past its
  keys), *Linear*, *Constant*, *Ease*, *Ease In*, *Ease Out*; before the first and after the last: *Hold*, *Cycle*,
  *Cycle with Offset*, *Linear*. A channel has a value, an expression or keys: an expression replaces keys and keys an
  expression; *Delete Channels* keeps the frame's value. `chf("../box1/tx", $F - 1)` reads a keyed channel on another
  frame. The **timeline** across the window's foot plays the network's range (saved with it), scrubs, and shows the
  current node's keys: drag one to move that frame's keys, right-click it for their interpolation. The **Curves** tab
  under the parameters is the animation editor: the node's keyed channels (x red, y green, z blue), keys to click,
  box-select and drag (to whole frames), a spline key's handles for its slopes (Option: one side), double-click to key a
  curve, Delete, F to frame; scroll pans, Control-scroll zooms. A keyed channel adds its value on the frame to its
  node's key, not the frame: frames where it holds cook once.
- **Animated placed assets.** A placed `proc:` asset whose network cooks differently from frame to frame plays its
  range (`?frames=12-48` another) by the scene's clock, 24 frames a second, round again: when the scene loads, each
  distinct frame is cooked (frames with the same cook key share one cook and one mesh; finding them cooks nothing), and
  its instance takes each frame's mesh as the clock runs. The assets its points place move with its frames when every
  frame places the same ones. One that doesn't read the frame is one still mesh, as before.
- **Subnetworks** (`Graph/ProcContents.swift`). A *Subnetwork* holds a network of its own: its inputs are the
  *Sub-Network Input* nodes inside (as many as the highest's number, each labelled; nothing wired: no geometry), its
  output the Output node inside, else the display flag. Double-click it or press Return to go in, U (or the bar's path,
  `geo1 › subnet1`) to go up; inside, the viewport shows that level's display node, cooked with the subnetwork's real
  inputs and parameters. Select nodes and press Shift-C (*Collapse into Subnetwork*) to put them in one: the nodes
  wired into them become its inputs, the one feeding the outside its output (more than one is refused), and the paths
  in expressions follow (`../box9` inside becomes `../../box9`, `../xform1` outside `../subnet1/xform1`; promoted
  targets too). *Extract Contents* puts them back. *Edit Parameter Interface…* (the node's menu, or the slider button in
  its parameter header) gives it parameters: add by type (Float, Integer, Toggle, Vector 2–4, String), name, label,
  default, range, order; inside, `ch("../name")` reads one, and its value on the subnetwork can be keyed or an
  expression like any other. A renamed parameter keeps its values and keys, and the `ch()` inside follow it. Paths now
  go up and down (`../../box1/sizex`, `../subnet1/box1/tx`); one that leads nowhere is an error saying so.
- **Asset nodes.** The Tab menu's *Procedural Assets* (and the right-click menu's) add a library asset as a node: its
  network is the asset's, put in from `Assets/Procedural` whenever the network changes (a changed asset recooks every
  network and placed copy that holds it), locked (shown, not edited) until *Allow Editing of Contents*; *Save to
  Definition* writes the edited network back to the library and locks it again, *Match Current Definition* drops the
  edits. Its parameters are the asset's promoted ones. An asset that contains itself is an error on its node; one the
  library lacks cooks the network it was saved with. A placed asset's nested assets add their material slots.
- **Cooking.** A node's output is kept under a hash of its kind, parameters and inputs (`ProcCooker`): an edit cooks
  that node and what is below it, undo finds the old outputs. Cooks run on a queue of their own. A subnetwork's or asset
  node's key is its own and its network's output's (nothing of ids or names: two equal subnetworks cook once); its
  network cooks in a pass of its own under its container's, and `info` names its nodes by the containers' ids
  (`n3/n2`).
- **Inspecting.** Over the viewport: point dots, point and primitive numbers, normals, colour by `Cd`, and
  **handles** (the current node's translate or origin as axes, a curve's points as crosses) dragged in the viewport.
  The spreadsheet lists the current node's elements, a column per attribute component.
- **Assets.** *Network ▸ Save as Procedural Asset…* writes `Assets/Procedural/<slug>.proc.json` (the network, its
  promoted parameters — a parameter row's right-click *Promote to Asset Parameter* — and the object's material slots).
  A scene file places it as `proc:<slug>`, or `proc:<slug>?seed=7&size=1.6` with its own values (*Place Copy in Scene*
  places one with the pane's values). It cooks as the scene loads, into the generated cache by the asset and its
  values (a load after that reads the mesh); copies with the same values share a mesh; a point with a string
  attribute `instance` (`proc:rock`, `mesh:<slug>`, `prefab:<name>`) places that asset at its frame (P, orient or N
  and up, pscale, scale). Saved assets reload in the dev build. The **Procedural (assets)** scene
  (`METALRENDERER_SCENE=procedural`) shows the demo's: a rock field (scatter → random orient and pscale → `instance`
  rocks), a fence swept along a curve, L-system bushes of three seeds, a big rock with its own size.
- **Procedural showcase** in the Scene picker puts all 33 furniture recipes, the service and humanoid robots, the BotConcept blockout, the drilled plate, bush,
  fence, rock and rock field on one stage. Click an exhibit to inspect it, then press **F** for a closer view. Furniture shows its recipe dimensions,
  seed and clutter. The procedural assets expose their editable parameters. Open **Object Inspector** with
  Option-Cmd-I if the panel was closed. The scene is also available as `METALRENDERER_SCENE=proceduralshowcase`.
- **A placed copy's values.** The main window's **Object** inspector (*Object Inspector*, Option-Cmd-I; it shows
  itself when a `proc:` copy is clicked, unless it was closed) lists the selected object of the scene's file and, for a
  procedural asset, the parameters it promotes: this copy's values in bold with a button back to the asset's default,
  the others at the asset's. A field submitted or a slider let go writes the object's `proc:<slug>?…` string into the
  scene's file (`Renderer.setPlacedAsset`, through `editPlaced`) and makes the scene again with the asset cooked with it;
  the copy stays selected. *Edit Asset in Modeller* opens the asset's network on a new object in the Procedural tab.
- **Scripted**: the scripted Modeller's `{"network": "new"}`, `{"node": {"add": "polyextrude", "after": "box1"}}`,
  `{"parm": {"node": "polyextrude1", "name": "dist", "value": 0.5}}`, `{"expr": {"node": "box1", "channel": "sizex",
  "source": "$F * 0.1"}}`, `{"frame": 12}`, `{"keyframe": {"node": "box1", "channel": "tx", "frame": 24, "value": 2}}`,
  `{"range": [1, 48]}`, `{"wire": …}`, `{"flag": …}`, `{"dive": "subnet1"}` (`".."` up, `"/"` the top),
  `{"collapse": {"nodes": [...], "name": "wall"}}`, `{"extract": "wall"}`, `{"interface": {"node": "wall", "add":
  {"name": "height", "value": 2, "range": [0, 10]}}}`, `{"node": {"add": "asset", "asset": "fence"}}`,
  `{"definition": {"node": "fence1", "action": "allow" | "match" | "save"}}` steps, by node name at the level shown,
  and the network in its state, expressions, keys, channel values, the path and the contents too
  (`ProceduralScripting.swift`).

Cook times at scale, release on the M4 Max (`ProceduralPerfTests`, `PROC_PERF=1 Tools/release.sh test --filter
ProceduralPerfTests`): a node's own cook, the best of three, nothing cached; the network's (its inputs too) where they
differ.

| Cook | Output | Node | Network |
|---|---|---|---|
| Scatter 1M points on a 100×100 grid | 1M points | 20 ms | |
| … relaxed, 2 passes | 1M points | 267 ms (was 2.7 s) | |
| Copy to Points: 10k boxes | 80k points, 60k prims | 1.5 ms | |
| Copy to Points: 10k spheres (8×12) | 740k points, 840k prims | 19.5 ms | |
| Attribute Wrangle over a 1000×1000 grid (3 attributes, noise) | 1M points | 4.1 ms | 14 ms (was 117 ms) |
| Resample a helix to 100k points | 99k points | 11 ms | |
| Sweep a 16-column tube along it | 1.6M points, 1.6M quads | 18.8 ms (was 94 ms) | 30 ms |
| Attribute Randomize a float on a 1000×1000 grid | 1M points | 2.3 ms | 16 ms |
| Attribute Noise added to it | 1M points | 22 ms | 33 ms |
| Attribute Randomize an int as a vector (converted) | 1M points | 3.8 ms | 13 ms |
| Attribute Promote P to prims, minimum | 1M points | 16.5 ms | 26 ms |
| Attribute Transfer of Cd from 1000 points, most out of reach | 1M points | 36 ms | 45 ms |
| Copy and Transform a 10×10 grid 5000 times | 500k points, 405k prims | 14 ms | |
| Wrangle reading an int attribute as a float (converted) | 1M points | 1.0 ms (was 3.1 ms) | 12 ms |
| Attribute Create by an expression per point (`@P.z * 2 + sin($PT)`) | 1M points | 4.7 ms | 13 ms |
| Ray: a 300×300 grid onto a sphere of 9k triangles, along a direction | 90k points | 3.2 ms (was 151 ms) | 5.5 ms |
| … to the nearest place (minimum) | 90k points | 18 ms (was 309 ms) | 20 ms |
| Voronoi Fracture of a 24×48 sphere into 100 cells, cut (exact booleans) | 4.9k points, 3k prims | 91 ms (was 4.4 s) | |
| … into 2000 cells, not cut | 113k points, 23k prims | 141 ms (was 5.0 s) | |

The wrangle's time leaves out its compile (above). What the profile showed and was fixed: `PointGrid` (fuse,
attribute transfer, relax, `nearpoint`) looked cells up in a Dictionary, and now uses a flat table; relax ran on one
core; Grid, Sweep and the polygons' winding made a small array per quad. Ray tested every triangle for every point, and now
walks a tree over them (`TriangleBVH`, EngineCore's SAH builder), which finds the same triangle (the lowest on a tie).
Voronoi Fracture built the input's BSP tree again for each cell's boolean (now once, each boolean working on a copy:
`BooleanOps.Operand`), asked its seed grid for every cell within twice the input's size (now the grid's points in
order when a query reaches all of them), measured the cell's corners after every neighbour (now after a cut that changed
it), and made its cells on one core (now all, merged in the seeds' order). Each change keeps the output bit for bit (the
test prints a fingerprint of each: of a SIMD3 its three lanes, the fourth being padding that differs run to run).

Unoptimised (Xcode's Debug build of the package; `PROC_PERF_SIDE=100` for a 100×100 grid) two of them were quadratic or
close to it. An attribute written row by row (`AttributeValues.set`), or appended in a merge loop, copied its whole column
each time: the optimiser removes that copy, an unoptimised build doesn't. Each case now takes the array out of the enum
before changing it. And every core's grid queries retained the grid's arrays per cell, all contending for the same
counts; the queries now read them through buffer pointers. At 10k points, before → after: Attribute Transfer 4.4 s →
30 ms, Copy and Transform's 5000 merges 1.1 s → 0.2 s, Attribute Randomize 7.6 → 2.2 ms; at 1M points the transfer
went from 650 s to 4 s.

Tests: `ProceduralExpressionTests`, `ProceduralGeoTests`, `ProceduralNodeTests`, `ProceduralCookerTests`, `ProceduralScatterTests`,
`ProceduralCurveTests`, `ProceduralWrangleTests`, `ProceduralAssetTests`, `ProceduralEditorTests` (MODELING_PNG writes the
tab's window; PROCEDURAL_DEMO=1 writes the demo's assets and scene file again), `ProceduralPerfTests` (the timings
above, with PROC_PERF=1).

### Geometry debug views

The View popup and key 9 cycle six views of what the primary rays hit (8 to 13), then the three virtual geometry views (16 to 18). They run as a separate pass (about 2 ms at 1280×800) only while shown, so normal frames don't pay for them. Colours are shaded by the facing ratio so shapes stay readable.

| View | Shows |
|---|---|
| Triangles | A random colour per triangle, for all geometry. Virtual triangles keep their colour when the cut's BLAS is rebuilt. |
| Clusters | A random colour per virtual-geometry cluster (up to 128 triangles); other geometry is grey. |
| Groups | A random colour per cluster group, the unit the DAG simplifies and streams. |
| LOD level | The cluster's DAG level on a blue (finest) to red (coarse) scale: finer near the camera, coarser far away. Generated plants: blue where their triangles are traced, green, orange and red for the three voxel levels. |
| Triangle size | Projected edge length in traced pixels: blue ⅛ px, green 1 px, red 8 px and more. Virtual geometry at the default error is mostly green-yellow; full-detail meshes are blue (sub-pixel triangles). |
| Traversal cost | The candidates (triangles and boxes) Metal's traversal hands each primary ray's query, log scale: blue few, red ~250. Metal can't count its nodes; the candidates are what can be seen of its work. |
| LOD error | Each virtual cluster's projected error in traced pixels against the cut's rule: green at the allowed error, blue finer. Red where the cluster is coarser than allowed, magenta where its group is already fine enough (the cut should have taken the coarser clusters). Only a cut chosen for another viewpoint shows either, such as the wait rule's. |
| Rebuilt | The instances whose BLAS was just swapped in, white, fading to their clusters' colours over 60 frames. |
| Cracks | The triangles, dimmed, with the back faces of closed meshes magenta: a hole in a closed mesh shows its inside. |

With virtual geometry off, the clusters, groups and LOD views are grey.

### Light debug views

Three views in the View popup (numbers 19 to 21) show the direct light, in any scene. They cost nothing unless chosen.

| View | Shows |
|---|---|
| Light tiles | Under MegaLights, each pixel's tile: the lights that reached it against the tile list's capacity (128 by default), on a heat ramp, magenta where the list overflowed. Under Sampled, the share of the candidates that could light the pixel. |
| Picked light | The light each pixel's direct-light sample came from, as a colour per light; black where nothing was picked. |
| Light bounds | The final image with each light's shape and reach drawn over it: spheres in yellow (their great circles and their reach), spots in orange (the cone's edges and its ring at reach), rects in cyan (their outline and a tick on the side they light), tubes in green, meshes in grey (their bounding sphere). Suns have none. |

Under MetalFX or the temporal AA the views are drawn after the upscaler, so they stay sharp.

### VG lab

The VG lab (scene `vglab`, shown as "VG lab" in the scene picker) is virtual geometry's test scene. Eight booths stand 30 m apart along +X on a grid floor under the sun. Each one tests a single thing with shapes whose answer is known, or with the gallery's models. Its signs are posts at the booth's front left, one more a booth, so a booth can be told by count.

| Booth | Bookmarks | What it tests |
|---|---|---|
| 1 Ladder | 01 Ladder, 01 Ladder side | A sphere and a golem at 1, 2, 4 … 256 m: every DAG level on screen at once. |
| 2 Cracks | 02 Cracks, 02 Cracks far | A sphere, a torus knot and a seam cube, closed, against a black wall: the Cracks view. |
| 3 Seams and thin | 03 Seams, 03 Needles | The seam cube's split normals and UVs, a comb of needles, a 1 cm sheet, and the maiden model. |
| 4 Grazing | 04 Grazing, 04 Grazing high | A 64 m hilly plane seen from low along it. |
| 5 Instance field | 05 Field, 05 Field inside | Torus knots on a grid 2 m apart (the instance count), and a row of benches. |
| 6 Movers | 06 Movers | Torus knots orbiting, spinning, squashed and stretched, one that comes and goes from 2 to 60 m, and an owl turning on the spot. |
| 7 Real content | 07 Real, 07 Real close | The four gallery models on plinths. |
| 8 Cold cache | 08 Cold far, 08 Cold near | The owl and the golem 200 m down the booth's line, for the cold-cache flight. |

To go to a booth, pick its bookmark in the settings panel's Bookmarks popup, or in the Debug window's Booth popup. The `go_to_bookmark` tool of the `metalrenderer` MCP server takes a bookmark's name, number or prefix.

The instance count is the field's (`objects`, 0 to 2000; the lab keeps at least one). Set it with `METALRENDERER_SCENE=vglab,objects=<n>`, the Debug window's Instances field, or `vg_set` with `instances`, which rebuilds the scene. The Debug window's Booth, Instances and Evict cache controls are the lab's; `vg_stats` and `vg_set` answer and drive virtual geometry from the MCP server too.

The benchmark: `METALRENDERER_BENCH=vglab` renders every bookmark still, at native resolution, with virtual geometry: Final, the six geometry views, and the three virtual geometry views. Normals and Triangles follow with full-detail meshes. Each setting is 8 frames, and the cold-cache flight ends the run. `METALRENDERER_BENCH_ONLY=vglab02` runs booth 2 only. With `METALRENDERER_BENCH_DIR` set, the PNGs and `vglab.json` go there; `vglab.json` holds each setting's virtual geometry report. `METALRENDERER_BENCH=vglabfly` flies the camera from booth 1 to booth 8 for 600 frames with the wait rule on, and writes `vglabfly.json`.

The eval: `~/.venvs/metalrenderer-eval/bin/python Tools/eval/vglab.py <vglab-run-dir> [--fly <vglabfly-run-dir>] [--json out.json]` prints a table of checks (PASS, FAIL, INFO or SKIP) and exits 1 if one fails. It checks:
* the Cracks views of booths 2 and 3 (closed shapes up close): at most 8 exact magenta pixels; elsewhere the count is information (see Limits);
* the LOD error views: the red and magenta share of the image (cut error beyond 1.05 or 0.95 of the pixel error) at most 0.1%;
* the silhouettes: the Triangles view with virtual geometry against the full-detail one, the pixels whose hit differs per pixel of the full-detail silhouette, within twice the pixel error;
* the cut's time at the instance field (5 ms at most) and the memory (1024 MB at most; over 512 MB is reported);
* no BLAS rebuilds in the last 8 history samples of a still setting (not the movers or the cold flight);
* with `--fly`: at most 1 BLAS rebuild a second per virtual instance over the flight, and the rebuilds a second, the cut's time, triangles and memory as information;
* the cold-cache flight's residency and fault counts, as information.

* **What it found:** the simplifier let a triangle turn over a few degrees a collapse at a time (each collapse only
  had to keep it within 87 degrees of where it was), so coarse levels of closed meshes had folds and fins: triangles
  facing into the mesh or standing across it, whose back faces the Cracks view showed (the field's torus knots, the
  movers, the grazing booth's view of the field: 91 to 670 magenta pixels). A collapse now also has to leave every
  triangle within 78 degrees of its corners' normals (`MeshSimplifier.minFacing`; the cache files are version 6, so
  every model's virtual geometry is built again on its next load). The cuts of the closed shapes are now closed and
  face out at every distance (`VGFoldTests`); the cut is 7.5% more triangles over the lab's bookmarks (6.6% more MB).
* **Limits:** a thin shape far away still shows a few back faces (the field's torus knots: 17 to 257 pixels): its
  tube, a few centimetres thick, simplifies to an error larger than its thickness, and its walls may cross within that
  error. The eval counts them as information outside booths 2 and 3.
* **Limits:** eviction (`vg_set` with `evict`, the Debug window's Evict cache, the cold booth) drops the meshes' cache pages with `msync` (MS_INVALIDATE) and `madvise` (MADV_DONTNEED), but not macOS's file cache. Measured: residency stays the same. So the cold step is only cold after `sudo purge`, which is run by hand. The report shows residency, so a warm run is visible.

### Solid shading

For iterating on scenes, physics and destruction, solid shading draws the frame plainly, as Blender's Solid viewport does. Its look (`RenderSettings.solidLook`, `solidTraceKernel` then `solidResolveKernel`) tells things apart:
* each surface is its material's colour (its texture's too), each object a few per cent lighter or darker than the next (`solidtint`);
* a fractured object's broken faces are darker and warmer (`Scene.markCutFace`);
* thin outlines show where objects meet, or where a surface turns or steps (`solidedges`);
* the scene's sun casts its shadow (`solidshadows`);
* corners and gaps darken with ambient occlusion: `solidaorays` short rays a pixel (1 by default), turned in a 4 × 4 pattern and filtered over that block, with no noise from frame to frame (`solidao`, `solidaoradius`);
* window glass is a tinted, outlined film over what is behind it.

`solidclassic=1` is the old look: every surface flat grey, lit by a studio light fixed to the camera (a key light from the upper left, a weak fill from the right, and an ambient that goes from sky to ground), with the surface's smooth normal. Its images are main's to the bit. The demolition scene opens in solid shading and gives it back when you leave it. The new look costs more than the classic one: in the demolition scene at 1920×1200, 7.3 ms against 2.8 (no shadows or AO: 5.2; each AO ray about 1 ms more). Turn it on with ` (backtick), App menu → Solid Shading (⇧⌘S), the Rendering section's "Solid shading" checkbox, or `METALRENDERER_VIEW="solid=1"`, which also works in benchmarks. The setting is saved with the others, and the window title says "solid" while it is on.

The classic look is one kernel (`solidKernel`, Shaders/Output.metal) that traces one camera ray per pixel and writes the drawable; the new one is two (the rays into three targets, then the picture). Nothing else runs:
* no shadows, light grid, MegaLights or many-light sampling;
* no GI, reflections, denoisers, fog or sky;
* no TAA, MetalFX or lens.

The scene's update still runs every frame: physics, cloth, soft bodies, hair, liquids, destruction, the crowd's skinning, the plants' wind, virtual geometry, and the TLAS. Everything that moves therefore shows where it is: rigid bodies, debris, ragdolls, cloth, the crowd and liquids' surfaces.

What isn't drawn:
* window glass in the classic look, so rooms show through their windows;
* the lights' shapes;
* billboard particles, which aren't in the TLAS;
* terrain water.

Turning solid shading off starts the denoisers' and MetalFX's histories over. Gizmos and click-picking work as usual.

The picture is drawn at the output size, which is what MetalFX would have made, so it stays sharp. Its cost scales with the pixel count. On the M1 Max (no hardware ray tracing), the stress building costs 0.37 ms at 640×400, 1.2 ms at 1280×800 and 2.5 ms at 1920×1200. U (upscaling off) draws it at the traced size; − and = change that size.

Whole frames on the M1 Max, measured with `METALRENDERER_BENCH_SPLIT=0` in release (`-m solid`), each scene's own look against the classic solid look, all moving:

| Scene | Look | Normal (ms) | Solid (ms) |
|---|---|---|---|
| Physics | physics look, 480×300 → 1440×900 | 11.8 | 9.9 |
| Destruction | cascades, 640×400 → 1920×1200 | 14.9 | 8.6 |
| City | cascades, 640×400 → 1920×1200 | 9.1 | 2.4 |
| Stress building (rooms) | cascades, 640×400 → 1920×1200 | 13.1 | 2.6 |
| Crowd | cascades, 640×400 → 1920×1200 | 17.6 | 12.9 |

In the city and the stress building, solid shading is 4–5× faster: the solid pass is the whole frame. The other scenes keep their own work.
* Physics: the simulation's steps, 6.9 ms.
* Destruction: the steps, 4.9 ms.
* Crowd: the skinned characters' BLAS refits, 6.2 ms. Its solid pass also costs more, 6.1 ms, because refitted trees trace slower.

Split timings come from the same mode without `METALRENDERER_BENCH_SPLIT=0`.

### Reference rendering

Rendering > Reference (key T) replaces the realtime picture with a converged one, for checking what the scene should look like. Samples are averaged over frames, and the average starts over whenever the picture would change: the camera moves or turns, the field of view or the resolution changes, any setting changes, the shaders are reloaded, the scene is rebuilt, or the scene's clock runs. With animation playing, every frame is a fresh one-sample image; pause (Space) to let it converge. The window title and the panel's stats line show how many samples are in. Upscaling, the lens effects and the denoisers are off while it is on, and it isn't saved between launches.

| Mode | What it averages |
|---|---|
| Accumulated passes | The frame's own passes, raw: path-traced GI (Ref. bounces), exact direct light (every light up to 1024 lights, sampled lights above), the reflection pass's specular, the fog's reference march. This is what the benchmarks' references are (`METALRENDERER_BENCH=gi`). Its limits are those of the passes: bounces past the first hit are diffuse, window glass gets a fixed ambient light and no refraction, area lights are their analytic irradiance times the visibility of one point, and the averaged light is multiplied by the current frame's albedo, so edges stay aliased. |
| Path traced | One kernel (`Shaders/PathTrace.metal`) traces whole paths from jittered camera rays (anti-aliased), Ref. samples/frame paths per pixel per frame. The same materials as the frame (Lambert + GGX); every bounce can be glossy. Window glass is a thin dielectric (Fresnel-weighted mirror, or straight on with its tint, which shadows take too). The volumetric fog is a participating medium: the same density field (height fog, noise, local volumes, albedo, phase function), met by every ray of the path, which scatters in it as often as it happens to (free-flight sampling), with shadow rays dimmed through it. Next-event estimation samples each light by solid angle, and the bounce rays also meet the lights; multiple importance sampling (power heuristic) combines the two. Up to 32 lights each is weighed at every point; with more, the light tree draws them (`LightTree.swift`, the suns apart) and bounce rays meet them at their visible shapes. Emissive meshes are lit by next-event estimation through the diffuse lobe and met by the specular one. The first 6 bounces draw Owen-scrambled Sobol points per pixel (white noise past them; `METALRENDERER_PT_SOBOL=0` for white noise throughout). Russian roulette after 3 bounces; no firefly clamp. |

Path traced's fog fills the scene's bounding sphere, the same bounds the realtime fog dims sunlight in: the sun's and the sky's light is what reaches the scene. It has no far cutoff, no haze and no ambient term (all three stand in for what the realtime fog leaves out); its light comes from the lights and the sky through the fog, scattered as often as it happens to, so it differs from the realtime picture: darker where the ambient term lit it, softer and brighter around lit shafts, and surfaces are lit through it (the realtime fog never dims a lit surface). A preset with no height falloff (the mixed room, the tubes garage, the emissive room) fills the whole sphere evenly, outdoors too: in the mixed room the dusk sun crosses some 40 m of it, and its patch on the floor is a quarter as bright as without fog. Light that gets in only through windows or gaps (the sky seen through the misty hall's windows) is found by bounce and scattered rays alone, so those scenes stay grainy longer. Camera rays see the lights' shapes as the frame does; with more than 32 lights a bounce ray that grazes a sphere light outside its shape's facets misses it. In fog, the first frames after a launch don't count until the fog's noise is made (in both modes). Ref. max samples stops adding samples once that many are in (the fog too). Costs at 640×400 on an M1 Max, one path per pixel and 8 bounces, as upper bounds (measured while another session kept the GPU busy): Cornell 13.6 ms, gallery 13.4, area lights 15.3, the stress hall 50, the emissive room 25, the mixed room 42, the misty hall 44 and the night market 55 (the last four with their fog).

### Denoiser settings

| Setting | Default | Effect |
|---|---|---|
| Separate direct / indirect | on | Filters the two separately. Indirect noise then no longer widens the filter across direct-light shadow edges. It doubles the denoiser's cost (about +0.45 ms at 640×400). |
| Filter passes | 4 (2 with cascades) | SVGF à-trous passes (1–5). Fewer passes give sharper contact shadows and more noise. With cascade GI and MetalFX off, SVGF filters direct light too, and 2 passes measured the same as 4. The slider sets the count for the selected GI method. |
| Edge tolerance (σ) | 2 | How different in brightness a neighbor can be and still be blended, in standard deviations. Lower is sharper and noisier. |
| History length | 16 frames | Temporal accumulation. Shorter means less lag on moving lights and shadows, and more flicker. |
| Anti-lag | off | Shortens the history where a fast and a slow running average disagree, which happens when the lighting changes. It helps most with long histories. |

### Scripts

A Swift script can run inside the running app, against its live engine: change what a scene has, the settings, the
camera, the time of day, which scene is loaded, and build a scene up a step at a time. The app compiles the script with
`swiftc` against the module files next to its own binary (`.build-dev` or `.build`), links it as a bundle against
itself (`clang -bundle -bundle_loader`) and loads it, so the script calls the engine's `package` API directly. Both the
dev build and the release build run scripts (`Sources/MetalRenderer/Scripting/`).

```bash
Tools/script.py Scripts/grid.swift
```

```bash
Tools/script.py -e 'renderer.camera.position = [0, 2, 8]'
```

`Tools/script.py` also has `--state` (the app's state as JSON), `--capture out.png [--scale 0.5]` (the next frame),
`--modeller STEPS` and `--modeller-state` (the scripted Modeller, below), `--serve` (a headless app, no window) and
`--quit` (a headless one). `--build dev|release` picks the app of that build.

**Two forms.**

* Short: plain statements, run once on the render thread before the next frame, with `renderer`, `scene` and `run` in
  scope (`Scripts/grid.swift`). It can declare local functions and types, not extensions.
* Full: the script declares `func run(_ run: ScriptRun)`, called on a thread of its own, so it can wait between steps
  (`Scripts/build-up.swift`, `Scripts/app-state.swift`).

`ScriptRun` is only what the threads need, not a facade over the engine:

| Call | Does |
|---|---|
| `run.render { renderer in … }` | Runs the closure on the render thread and returns its value |
| `run.waitForScene()` | Returns once the scene the settings ask for is installed |
| `run.wait(frames:)`, `run.wait(seconds:)` | Waits while the frames go on |
| `run.onFrame { renderer, dt in … }` | A closure every frame, until the script runs again or calls `run.stop()` |
| `run.capture(path, scale:)` | The next frame as a PNG |
| `run.arguments`, `run.fail(_)` | The arguments after the script's path; the run's failure (exit status 1) |

`print` goes back to whoever ran the script. A run that is done is on screen: the runner waits for the scene it asked
for. Compile errors name the script's own lines; the app keeps running.

**What a script builds goes into the scene's file.** `renderer.editPlaced { file in … }` edits the
[scene file](#scene-files) of the scene the settings ask for and writes it at once, as the placement editor does
(which now goes through it too). Objects only moved, turned or scaled move live; anything else makes the scene again
from the file. `editPlaced(save: false)` moves without writing, for motion every frame. Scripts can register prefabs of
their own (`SceneFile.register(prefab:)`), but those exist only while the script is loaded: after a relaunch the file
says "no asset" until it runs again.

**The stage** (`METALRENDERER_SCENE=stage`) is an empty floor under the sun, with named materials for a file's objects
(`white`, `grey`, `black`, `red`, `orange`, `yellow`, `green`, `blue`, `purple`, `wood`, `stone`, `plastic`, `metal`,
`gold`, `mirror`, `glow`). It remakes quickly, so a script building on it shows each step at once.

**Without the window:**

* `METALRENDERER_BENCH=script METALRENDERER_SCRIPT=<file.swift>` runs a script on the stage, then takes one shot
  (`METALRENDERER_BENCH_DIR`).
* `METALRENDERER_BENCH=serve` holds the stage with the socket open, at about 30 frames a second, until a tool sends quit.

**The socket.** The windowed app always listens (`METALRENDERER_SCRIPTS=0` turns it off). A benchmark listens only in
`serve` or with `METALRENDERER_SCRIPT_SERVER=1`. The socket is `/tmp/metalrenderer-<uid>/<pid>.sock`, and its path is
in `<build>/script.socket`. Each request is one JSON line (`{"path":…}`, `{"state":true}`, `{"capture":…}`,
`{"place":…}`, `{"move":…}`, `{"remove":…}`, `{"camera":…}`, `{"modeller":…}`, `{"quit":true}`), answered with JSON lines
up to `{"exit": n}`. Another module's requests (`modeller`) come through `ScriptRequests`, where it registers them: the
engine names none.

**Typed commands.** The common single edits need no script and no compile (`SceneCommand`): `place` (an object by
asset, name, position, rotation in degrees or a quaternion, scale and material; one of the same name is replaced),
`move` (live), `remove` (by names or a name prefix) and `camera` (a position, `lookAt` or yaw and pitch, the field of
view):

```bash
Tools/script.py --send '{"place": {"asset": "prefab:box", "name": "Crate", "position": [0, 0.5, 0], "material": "wood"}}'
```

**Claude (MCP).** `.mcp.json` registers `Tools/mcp/metalrenderer.py`, a stdio MCP server with no dependencies. Its
tools: `run_swift` (optionally with the frame after it), `scene_state`, `capture`, `place_object`, `move_object`,
`remove_objects`, `set_camera`, `go_to_bookmark`, `switch_scene`, `set_settings`, `modeller`, `start_headless` and `quit_headless`. The
`app-control` skill says which to use when, and when a script written again and again becomes a typed command.

**The Modeller, scripted.** The socket's `modeller` request drives a [Modeller](#the-modeller) of the app's own,
offscreen: in a headless app, or beside the window's, whose Modeller it never touches (`ScriptModeller`,
`Sources/Editors/Modeling/Scripting/`). Its steps are what a user does, in order:

| Step | Does |
|---|---|
| `{"keys": "tab 3 ctrl+r shift+a f3"}` | Chords through the keymap (`ctrl+`, `shift+`, `alt+`, `cmd+`) |
| `{"type": "1.5"}` | Each character a key: a typed value, or F3's query while the search is open |
| `{"click": P, "button": "left", "mods": "shift", "count": 2}` | A click; `P` is `[x, y]` in the viewport (points from its top left, 1000 × 640) or `{"world": [x, y, z]}`, where the camera shows it |
| `{"drag": [P, …], "pressure": [p, …], "steps": n}` | Press, moves, release: box select, gizmos, sculpt strokes |
| `{"move": P}`, `{"scroll": dy, "at": P}` | The mouse (a modal operator follows it), the wheel |
| `{"run": "Bridge Edge Loops"}` | An operator of the mode's menus by name or path (F3's list); a name several have lists them |
| `{"pick": "At Center"}` | An item of the popup the last key opened (W, X, M, Shift-A …) |
| `{"add": …}`, `{"mode": …}`, `{"selectMode": …}`, `{"tool": …}`, `{"shading": …}`, `{"workspace": …}`, `{"brush": …}` | The window's buttons |
| `{"open": {"primitive"\|"asset"\|"file"\|"selection": …}}`, `{"new": true}`, `{"save": "Name"}`, `{"place": true}` | Documents; `place` puts the saved model in the app's scene (`mesh:<slug>`) |
| `{"size": [w, h]}`, `{"wait": s}`, `{"close": true}` | The viewport's size; a pause; the Modeller gone (the next step makes a new one, with Blender's cube) |

After the steps come its state (the mode, the operator running and its hints, the popup or search open, each object's
counts, selection, modifiers and bounds, sculpt mode's mesh) and a picture: `viewport` (its raster viewport), `window`
(the whole window as AppKit draws it, sized so its viewport is the script's) or `rendered` (the Rendered view's
path-traced stage, after `{"shading": "rendered"}`, once its scene is in and 32 frames on).

```bash
Tools/script.py --modeller '[{"keys": "tab 3"}, {"click": {"world": [1, 0, 0]}}, "e", {"type": "1"}, "return"]' --view window --capture m.png
```

A full-form script has the same through `run.modeller` (`import Editors`, `Modeling`): `keys`, `type`, `click`,
`click(world:)`, `point(_:)` (where the camera shows a point), `drag`, `run`, `pick`, `open`, `mode`, `document`,
`edit { }` (one undo step), `json` (the state), `capture(_:scale:to:)`, `perform(json:)` and `close`. From the render
thread (a short script) it refuses. `Scripts/modeller-tour.swift [folder]` tries the edit tools one after another
(extrude, loop cut, edge slide, bridge, spin, F3, knife, a sculpt stroke and its undo), checks each, and with a folder
writes the window after each and the Rendered view. Saving writes `Assets/Models`: start the headless app with
`METALRENDERER_MODELS=<folder>` to keep a test's models out of the repo.

**Limits:**

* A trap in a script (an index out of range, `fatalError`) takes the app down.
* Bundles are never unloaded: about 100 KB a run, and Objective-C classes a script declares print "implemented in both".
* A script compiles against the binary that runs: after a build, relaunch the app before running scripts again (the app
  says so).
* The first compile in a build folder takes a few seconds (the module cache); later ones well under a second.

## Source layout

The code is in modules, each a target of `Package.swift` in a folder per feature:

| Module | Folder | Holds |
|---|---|---|
| `EngineCore` | `Sources/EngineCore` | What every module shares and that knows no scene or renderer: maths, `SourceTree` and the assets' folder, the load activity; offline geometry (BVH, mesh builders, simplification, SDF shapes and volumes, the virtual geometry builder); file formats (glTF, EXR, cache and section files); textures (sets, streaming, generated ones); the GPU structs every module reads (`GPU/GPUTypes.swift`), compute passes, the kernels and their pipelines |
| `Plants` | `Sources/Plants` | The plants: species and their parameters, the generator (stems, leaves, meshes, voxels, textures), programs and their stages (`Program/`, the built-in ones in `Programs/`), graphs and their Swift (`Program/Swift/`), habitats, the catalog and its store (`Assets/Plants`), the workshop's settings. Tracing them in a scene (descriptors, voxel levels, the wind's structures) is the engine's |
| `Physics` | `Sources/Physics` | The physics: rigid bodies and their CPU and GPU steps (`PhysicsCPU+*`, threads, the stepper), shapes and collisions, joints, particles and cloth, soft bodies, muscles and skin, hair, liquids, and the destruction inside the step (`Destruction/`: fracture, demolition); its GPU structs and settings. The scene's side (`Scene+PhysicsWorld`, the rigs, `CharacterRig`) is the engine's |
| `Characters` | `Sources/Characters` | People: their DNA and bodies, faces, skin, hair, muscles and skeletons (the atlases), animation (FBX, the Mixamo library), the crowd and its skinning, a character's rig for the physics, the catalog and store, the workshop's settings; on the plants (their parameter rows) and the physics. Putting them in a scene (`Scene+Characters`, the crowd's parts) is the engine's |
| `Effects` | `Sources/Effects` | GPU particles (emitters, fields, colliders, their textures and maths) and effects as graphs (the VFX graph and its nodes, the lowering, the interpreter, generated Metal and its compiler, the library and store, the gizmos), with their GPU structs and settings; on the physics (its break events emit particles). Running them in a scene (`Scene+Effects`, the stage, `VFXLive`) is the engine's |
| `Materials` | `Sources/Materials` | The Material Designer's graphs and nodes, their plan, compiler, engine and bakes (generated Metal and Swift), the library (Mireland's, the scans') and store, scanned materials; the Material Painter's documents, brushes, bakes, smart materials, unwrapping and packing, its GPU structs; on the effects (the graphs' curves and gradients). Their part of a scene and a frame (assignments, displacement, the painter's session) is the engine's |
| `Buildings` | `Sources/Buildings` | The building generator (plans, the planner, facades, roofs, styles and their definitions, plan edits), interiors (furnishing, furniture, props, lifts, controls), the city's plan, the catalog and store, the walker and its colliders, the workshop's settings; on the physics (an interior's doors and loose furniture are bodies). Putting them in a scene (`Scene+Buildings`, `Scene+Interiors`, `Renderer+Interiors`) is the engine's |
| `Landscape` | `Sources/Landscape` | Terrain (its fields, grid, base, brushes, generator, erosion, painting, scatter, sector meshes, documents and store, the ground's look), water (its fields, looks, waves and spectrum, the world's) and the open world (its places and tiles), which reference each other; on the plants, the physics and the buildings (the ground and the world are dressed with them). Putting them in a scene and a frame (`Scene+Terrain`, `Renderer+Terrain`, `Renderer+Water`, `Scene+World` …) is the engine's |
| `Modeling` | `Sources/Modeling` | The modeller: editable polygon meshes (`EditMesh`) and their operations (edit mode, the modifier stack, UV seams and unwraps), sculpting (the sculpt tree, brushes, masks and face sets, multires, dynamic topology, voxel remesh), model assets (`Assets/Models`) and OBJ/glTF files, and the modelling window's raster viewport and its shaders (`Sources/Modeling/Shaders`); on the materials (the painter's unwrap, its glTF writer). Putting a model asset in a scene and the Rendered view's stage are the engine's |
| `MetalRenderer` | `Sources/MetalRenderer` | The engine: `Scene` and `Renderer`, and each system's part of a scene and a frame (`Scene+Feature`, `Renderer+Feature`: building it into a scene, its GPU work, its descriptors), the settings, the benchmark harness, the editors' workshop scenes and the Cornell room. The shaders sit at its top |
| `Editors` | `Sources/Editors` | The app around the renderer: the window, its menus and panels (`App/`), the settings panel, and every editor's UI, each in its feature's folder |
| `Game` | `Sources/Game` | The demo scenes (below) |
| `MetalRendererApp` | `Sources/MetalRendererApp` | The entry point: registers the game's scenes and runs the app |

The modules reach each other through `package` declarations (nothing is `public`). Each depends on the ones below it:

```
EngineCore ─┬─ Plants ──────────────────────────┬─ Characters (Plants, Physics)
            ├─ Physics (CPhysicsAtomics) ───────┼─ Buildings (Physics)
            │                                   └─ Effects (Physics) ── Materials (Effects) ── Modeling (Materials)
            └─ Landscape (Plants, Physics, Buildings)
MetalRenderer, the engine (every system) ── Editors, Game (the engine and the systems they name) ── MetalRendererApp
```

The editors and the game know nothing of each other; the tests (`Tests/MetalRendererTests`) import them all.

* **What a change rebuilds:** its module, and the modules above it only when it changes the module's interface. An
  editor's or the game's edit leaves the engine as it was; an engine edit that keeps its interface leaves the editors
  and the game.
* **Where a file goes:** code that touches `Scene`, `Renderer` or `SceneBuffers` internals, or takes a `Scene` or a
  `FrameEncoder`, is the engine's. What needs neither, and that more than one module uses, can be the core's. An
  editor's UI is the editors', an editor's model of the data (what it edits, how) the engine's
  (`VFX/VFXEffect+Editing.swift`). The engine never calls the editors: they read its reports (`RendererStatus`,
  through `RendererController`) and send it work.
* **Calls across modules.** No function body crosses a module unless it is `@inlinable` (`Package.swift`: no
  cross-module optimisation, `-disable-cmo`, and in the testable release build its pass too,
  `-sil-disable-pass=cmo`, which would still carry every small function's body into the modules above). So a function,
  computed property or initializer of another module is a call. A helper a loop of the frame's calls per element is
  an `@inlinable package` free function on plain types in its module (`translate`, `sdfJoin`): an `@inlinable` body
  can't name a `package` type, and a `package` type's `@inlinable` members don't reach the modules above.
  `Tools/perf/hotcalls.py` fails on a hot loop's call into another module, and `--against` a build of main on
  anything a hot or a per-frame loop (`Tools/perf/boundary-functions.txt`) calls that it didn't before.
* **An `@inlinable` body** is part of the modules that inlined it, but its edit doesn't change the module's interface,
  so the build wouldn't rebuild them. `Tools/build.sh` and `Tools/release.sh` (the release build: use it rather than
  `swift build -c release`) run `Tools/modules/inlinable.py` first, which compiles the modules above again when one
  of their `@inlinable` bodies changed.
* **Moving code between modules:** `Tools/modules/` has what did it (`moveblocks.py` moves declarations between files,
  `addimport.py` adds the imports, `loop.sh` builds and runs `pkgfix.py`, which marks `package` what the build above
  can't see and writes the initializers it calls, `markmembers.py` marks a type's members for SwiftUI views, whose
  errors don't name what they can't see; `imports.py` keeps a module's imports to the modules it depends on: a file
  that moved keeps the imports it had, and one of a module its target doesn't depend on builds only by chance).

The game:

* **`Sources/Game`, the game:** the demo scenes. It holds their builders, what suits each scene (fog, sky, lens,
  camera, day: `GameScenes.swift`), their settings rows (`Settings/GameScenes+Rows.swift`) and the benchmark modes
  that show them (`Benchmark/`).
  * It reaches the engine through its `package` declarations, marked where the game uses them.
  * A change in it recompiles only the game target.

**How a scene is found.** A scene is a `SceneKind`, which is a name (`Scene/SceneDefinition.swift`). Its
`SceneDefinition`, registered in `SceneRegistry`, holds its builder, its traits (`simulates`, `isCity`, `hasPlants`…)
and its presets. Everything the engine asks of a scene goes through it: what it is, how to build it, what suits it.
The engine never names a game scene.

* **Who registers what:** the engine registers its own scenes, the Cornell room and the workshops. The game registers
  the rest from `GameScenes`, which the engine finds by its Objective-C name, so the engine needn't import the game.
* **Editors:** an editor opens a game scene by its role (`SceneRole`: the city, the forest, the Fracture Editor's
  courtyard), and by `SceneDefinition.effects` (the VFX editor's previews).
* **Saved settings** from before the split hold the scene's old enum number. They read back by it
  (`SceneKind.numbered`).

**A scene's gameplay** is a `SceneBehaviour` (`Scene/SceneBehaviour.swift`), which its definition makes with the
scene (`SceneDefinition.behaviour`); it lives on the scene and goes with it.

* The renderer gives it, on the render thread:
  * the frame (`update`, before the camera moves);
  * the keys and clicks first;
  * the right button and the captured mouse's moves;
  * the physics' poses as drawn.
* It describes what the view shows over the frame as a `SceneHUD`, which the engine's `SceneHUDView` draws: lines of
  text in a corner, a crosshair, and whether a click captures the mouse.
* The game's two are the demolition's player (`DemolitionPlayer`: weapons, the walker, the captured mouse) and the
  destruction's tools (`DestructionPlayer`).
* Their physics, which runs inside the step over many bodies, stays in the engine (`Physics+Demolition.swift`,
  `Physics+Fracture.swift`). The behaviours drive it with commands (`Scene.physicsCommand`).

### Scene files

A scene's hand-placed content can be a binary file, `Assets/Scenes/<scene>.scene` (`IO/SceneFile.swift`). It holds:

* objects: an asset each (`prefab:box`, `prefab:ball`, `prefab:quad`, a game's own prefabs, or `model:<path under
  Assets>`), a position, rotation and scale, a parent, and a named material (`Scene.nameMaterial`);
* lights;
* generators with their seeds and parameters;
* the camera.

**How a scene is built with it.** The scene is built by its builder first, then gets what its file places
(`Scene.place`), so the file is a layer on what the code generates.

**The format.** It is a `SectionFile`: mapped, with each section an array of one fixed-size record, so nothing is parsed
and a file of thousands of objects reads in milliseconds. A record layout change bumps `SceneFile.version`, and a file
of another version reads as no file.

**Editing it in the view.** Select a placed object (a click), then:

| Action | Does |
|---|---|
| Drag an arrow | Moves the object along that axis |
| Option-drag an arrow | Turns it about that axis |
| Control-drag an arrow | Scales it along that axis |
| End | Drops it onto the ground |
| Delete | Takes it out |
| Command-J | Copies it beside itself |
| Command-N | Puts a box in front of the camera |

Every change is written to the file at once, so placing needs no build.

**Diffs.** git shows the files' diffs as text through `Tools/scene/scenedump.py` (`.gitattributes`), once per clone:

```bash
git config diff.scenedump.textconv "python3 Tools/scene/scenedump.py"
```

**Placing a new file:**

* A new demo scene is a builder in the game's feature folder plus an entry in `GameScenes.scenes()`.
* A `Type+Feature.swift` extension (`Scene+Water`, `Renderer+Terrain`) sits in its feature's folder of the engine.
* An editor's UI sits in the editors' folder of its feature (`Sources/Editors/Buildings`).

**Shaders, assets and tests:**

* The shaders stay at the engine's top: `Shaders.metal`, `Shaders/`, `ShadersVFX.metal`, `ShadersMaterial*.metal` and
  `MaterialShaders/`.
* Code finds the shaders, the assets and the fixtures through `SourceTree` (`EngineCore/Util/SourceTree.swift`), not
  from its own path.
* The tests in `Tests/MetalRendererTests` import every module and use the engine's folders.

The core's folders: `Util/` (maths, catalogs, `SourceTree`, `Assets`, the load activity), `Geometry/` (BVH, mesh
builders and shapes, simplification, clusters; `SDF/` shapes and volumes; `VirtualGeometry/`'s builder and `VGMeshArrays`, a mesh as plain arrays), `IO/` (glTF,
EXR, cache and section files), `Textures/` (texture sets, streaming, generated textures) and `GPU/` (the shared GPU
structs, compute passes, kernels and pipelines, the shader source's splicing).

The engine's folders:

| Folder | What is in it |
|---|---|
| `Settings/` | `RenderSettings` (`Settings.swift`), the scenes' settings (`SceneSettings.swift`), the table of names, the store |
| `Renderer/` | The renderer, cut by stage (`Renderer+Setup`, `+FramePlan`, `+Encoding`, `+Stages`, `+GI`, `+Sky`, `+Input`, …), the frame encoders, the backends, the surfaces, what it reports (`RendererStatus`, `DebugInfo`); `Lighting/` and `Post/` |
| `Scene/` | `Scene` and its parts (`+Animation`, `+GPUData`, `+Construction`, `+EmissiveLights`, `+Kit`: what every builder shares), the scene registry (`SceneDefinition`), its buffers, navigation |
| `Geometry/` | `VirtualGeometry/` (Nanite-like: streaming, the cut, tracing), `SDF/` (the scene's SDF buffers), the scene's mesh shapes |
| `Physics/` | The scene's physics world (`Scene+PhysicsWorld`: building it from a scene, drawing its bodies) |
| `Destruction/` | The tools' rigs; `Fracture/` (a scene's fractured objects) |
| `Buildings/` | The buildings in a scene: the workshop, the city's and the open world's (`Scene+Buildings`), interiors on demand (`Interior/`) |
| `Plants/`, `Characters/` | The plants in a scene (tracing, voxel levels, the forest, the workshop); the characters in a scene (the workshop, the crowd's meshes and instances) |
| `Terrain/`, `Water/`, `World/` | The landscape in a scene and a frame: the terrain's scene, rocks, scatter and workshop, its GPU side and editing; water's; the open world's scene |
| `MaterialGraph/`, `Painter/`, `Textures/` | The materials in a scene and a frame (procedural materials, displacement, assignments, the pick), the painter's session and its GPU work, scanned materials on meshes |
| `VFX/` | The effects in a scene: the VFX stage, `Scene+Effects`, `VFXLive` (what the editor sees of them running) |
| `ProjectGraph/` | Outlines, overrides, the Project Graph's model |
| `Benchmark/` | The harness (`Benchmark.Config`, the mode lookup), the renderer's side |
| `IO/` | Scene files and placing their objects, glTF models in scenes |
| `Scripting/` | Swift scripts in the running app: the source a script is made into, the compiler, the runner, `ScriptRun`, the socket (`ScriptServer`), the typed commands (`SceneCommand`) |

The editors' folders: `App/` (the window, the view, the controller, panels and overlays, the day bar, the graph
editors' canvas, the virtual geometry graph in `VGGraphView.swift`), `Settings/` (the settings panel), and one per editor named as its feature's: `Plants/`,
`Buildings/` (with the floor plan), `Characters/`, `Terrain/`, `MaterialGraph/`, `Painter/`, `VFX/`,
`ProjectGraph/`, `Destruction/Fracture/`.

The game's folders follow the engine's: `Scene/Builders/` (the light scenes, the stress test, the showcase, Mireland, the VG lab in `VGLab/`),
`Physics/Scenes/`, `Buildings/City/`, `Destruction/` (the courtyard, `Demolition/`: the office and its blueprint),
`Characters/Crowd/`, `Geometry/SDF/`, `Particles/`, `Plants/` (the forest), `IO/` (the gallery), `Settings/`, and
`Benchmark/` (the modes: `Benchmark+Modes` lists them; `+Timing`, `+Quality`, `+Checks`, `+Realism`, `+VGLab` for the lab's modes), with each
feature's own modes in its folder (`Water/`, `Terrain/`, `Buildings/`, `Destruction/`).

## How a frame works

```
CPU    animate what moves or flickers (objects, lights)  ->  write those instances, lights and materials into this
       frame's buffers (triple-buffered; what never changes is written once per buffer)
       instance descriptors: the plants name their variant (phase bucket, leaf share) and carry their lean
       virtual geometry (background thread): Nanite cut per instance -> the cut's triangles gathered -> Metal
       builds a BLAS over them on its own queue, where the cut changed
GPU 0  the scene's structures, ahead of every ray (TraceScene: the TLAS and what hits read, at buffer 1):
       physics: the steps since last frame (bodies' and particles' grids, pairs, contacts, every substep in one
       threadgroup), then the bodies' and particles' instance records and descriptors, and the cloths', soft
       bodies' and strands' vertices -> refit their structures (with the crowd's)
       crowd: crowdPoseKernel + crowdSkinKernel -> refit the pose slots' structures
       wind: plantWindKernel poses the plants' variants -> refit each variant a plant names (an encoder each)
       TLAS: refit; rebuild every 16 frames, or when a descriptor names another structure (a new cut, another
       variant or voxel level); a scene in which nothing moves has one, built with the scene
       textures: map + upload the mip levels last frame's hits asked for (sparse textures), unmap unused ones
    1a regirBuildKernel  many lights: the light grid, per cell (2 levels x 16^3) 32 reservoirs of 8 table draws by
                       luminance toward the cell, from this frame's lights (sampled lights', GI's, the reflections' and
                       the fog's light samples draw from it)
    1b lightMapKernel  per-light distance maps (radiance cascades, path tracer with light maps)
    2  traceKernel     primary ray -> G-buffer (normal, depth, albedo, emission, motion, world position)
                       direct (references only): 1 shadow ray per light up to 1024 lights, sampled lights above
                       indirect (path traced): cosine-sampled path, NEE at every bounce
                       (lighting is stored without albedo so the denoiser can blur it freely)
    2r pathTraceKernel Reference "Path traced" (replaces everything from 1a to 4): whole paths per pixel into a running
                       mean, then tonemapKernel into the drawable
    2a glassKernel     scenes with window glass: the camera ray against the panes in front of the traced surface ->
                       what comes through them into the albedo, F0 and emission; the first pane's mirror ray,
                       its hit lit by 1 light sample, into the emission
    2e meshLightsKernel (references only) emissive meshes: 1 light by its proxy, 1 triangle by emitted power, 1 shadow ray
    2g sampledLightsKernel  sampled lights (Sampled; replaces 2's and 2e's direct light): per ray
                       (1), 8 candidates + the suns resampled by unshadowed luminance, 1 shadow ray ->
                       diffuse direct light (denoised by SVGF or MetalFX) and direct specular (added by the reflections)
       megaLightsCullKernel + megaLightsSampleKernel  MegaLights (the default), in 2g's place: each 16x16 tile's
                       light list, then per pixel 2 list + 1 tree light samples + the suns, 1 shadow ray each -> as 2g
    2b cascades        probes -> trace + merge per cascade (top down) -> SH projection -> resolve
    2d reflectionKernel glTF specular materials: 1 GGX ray per pixel, hit lit by 1 light sample + this frame's
                       diffuse GI on screen; / specular albedo; temporal + 2 a-trous passes
                       (fog: dimmed along the ray, + in-scatter from 1 point with 1 light sample)
    0b sky             atmosphere / image sky: skyMeanKernel (clear-sky mean) -> skyKernel (1/16 of the texels:
                       atmosphere + clouds) -> cloudShadowKernel (256^2 over the ground) -> sky mips
    2f fogInjectKernel fog on: per froxel (8x8 px x 64 slices) 1 point in front of the surfaces, 1 light, 1 shadow
                       ray, blended into last frame's grid; fogIntegrateKernel: in-scatter + transmittance front to back
    3b temporalKernel  SVGF for indirect light: reproject last frame, reject disocclusions, blend, track variance
                       (cascade indirect light skips the denoiser unless you enable it)
    4  atrousKernel x4 edge-aware wavelet filter (step 1, 2, 4, 8)
    5  compositeKernel direct light (diffuse + GGX) + indirect, x albedo, + reflections x
                       specular albedo + emission -> x fog transmittance + fog in-scatter -> tone curve
                       -> drawable (sRGB format: the GPU encodes), or with upscaling the raw linear light at render resolution
    6  upscale         MetalFX's denoising scaler (in place of 3-4), then tonemapKernel into the drawable
```




With radiance cascades, 2b and 3–4 don't depend on each other. The frame then uses one concurrent compute encoder and runs them in lock step, with a barrier after each step: light map + trace + probes, then temporal + the top cascade, each à-trous pass + the next cascade down, and so on. Small dispatches on M1 leave the GPU partly idle, so this overlap saves about 0.2 ms. The path tracer runs in order.

| File | What it holds |
|---|---|
| `Renderer.swift` | Metal setup, scene loading, the frame (its plan, its stages, their encoding), input; the scene's structures' updates each frame (refits, the top-level structure) |
| `Pipelines.swift` | The shader compile and every compute pipeline as one set, built in parallel off the main thread; the big kernels' variants with a configuration's flags compiled in |
| `TraceScene.swift` | The scene as every ray-tracing kernel gets it at buffer 1 (`TraceSceneArgs`, one per frame slot): the top-level structure by resource ID, virtual geometry's tables, the plants' parts, the wind, the leaf cards' alpha layers and the mesh arrays their test reads, the `RT_STATS` counters |
| `BVH.swift` | A binned-SAH builder over boxes (SDF volumes), and the small trees over virtual geometry's clusters, stored in their pages, which order each cluster's triangles and no shader reads any more |
| `Settings.swift` | Every user-adjustable setting, with defaults and ranges |
| `SettingsTable.swift` | Every setting once: its place in the settings, its `METALRENDERER_*` name and its panel row |
| `SettingsPanel.swift` | The Render Settings panel, built from the table |
| `SettingsStore.swift` | Saves and restores the settings between launches |
| `SettingsEnv.swift` | The settings as `METALRENDERER_*` variables, both ways: Copy as Env and the parser, from the table |
| `DebugPanel.swift` | The Debug window: frame graph, pass timings, scene, virtual geometry, textures, memory, the ray queries' counters |
| `LoadActivity.swift` | What loads in the background: loads made of steps, the streams after a scene is in (thread-safe; the loaders report to it) |
| `LoadingOverlay.swift` | The loading overlay over the view (AppKit), refreshed ten times a second while something loads |
| `Upscaler.swift` | MetalFX's denoising scaler and the sub-pixel jitter sequence (also the temporal AA's) |
| `RadianceCascades.swift` | Radiance cascades: probe textures, radiance atlases, per-frame passes |
| `MeshSDFBuilder.swift` | The distance-field bake: sparse bricks with a coarse grid beyond them, signs by flood fill, two-sided surfaces, heightfields |
| `BlueNoise.swift` | Void-and-cluster blue-noise generator, and the tile's cache file |
| `CacheFile.swift` | Where the app keeps what it derives (`~/Library/Caches/MetalRenderer`) and how it writes it; the launch timer |
| `SectionFile.swift` | Cache files of arrays behind a table of sections, and the generated scenes' cache folder (its names, its cap) |
| `Benchmark.swift` | Benchmark mode (`METALRENDERER_BENCH`): a setting of a run (`Config`), the frame clock, timing table and PNG capture |
| `Benchmark+Modes.swift` | The benchmark modes: each one's list of settings |
| `Scene.swift` | The Cornell and gallery scenes: meshes, materials, instances, animation paths; the light types, their poses and visible shapes, shadow-denoiser groups, emissive-mesh lights and the light table; glTF models and their lights |
| `Scene+Stress.swift` | The stress test's building: its zones, props and their paths, fixtures and the lights that ride vehicles, arms and hoists |
| `Scene+Lights.swift` | The six light demo scenes, the Misty hall and the fog volumes, the Open valley, the Night market, and the light-check scene the `lightcheck` benchmark renders |
| `Scene+Forest.swift` | Generated plants in a scene (`Flora`: materials, textures, assemblies and their wind bones) and the Forest |
| `World.swift` | The open world as a function of a seed and a place: ground, cities with their blocks, roads and fields, the roads between cities, where trees and ground cover stand; its day (`Heavens`: the sun, the moon, when the lights come on) |
| `WorldTile.swift` | A tile of the world at a level of detail: its meshes, its trees, its lights, its file |
| `Scene+World.swift` | The Open world scene: the tiles around the camera's, which tile that is, and by night the nearer tiles' lights |
| `SceneBuffers.swift` | A scene on the GPU: its geometry's buffers, its instances' records, Metal's acceleration structures; made off the main thread. `MeshBlock`: a borrowed mesh's buffer, which scenes share. `InstanceBlock`: a group of instances, likewise |
| `Foliage.swift` | The plant generator: skeletons, the leaf and card distributors, a plant from its species (its wood and twigs as an assembly), the plant library |
| `Growth/Grower.swift`, `Growth/LightField.swift`, `Growth/Mesher.swift`, `Growth/LeafOutline.swift` | The growth simulation (buds, hormones, light, senescence, gravity; ages; the twigs and their distributor); the shadow grid it grows in; branches as tubes with flared, buttressed feet; the scanned leaves traced into outlines |
| `FoliageSpecies.swift` | The built-in species' palette sizes and variants, for the tests |
| `FoliageMesh.swift` | Stems, leaves, cards and grass as meshes; a plant baked into plain meshes; the mesh checks |
| `FoliageTextures.swift` | Generated textures: bark, leaves, grass, and the leaf cards' pictures and alpha masks |
| `FoliageVoxels.swift` | The plants' voxel grids for the distance level of detail, made from the library's plants |
| `PlantTracing.swift` | The plants in Metal's structures: each assembly's variants (wind phases × leaf shares) by multi-level instancing, the plants' descriptors, the wind's posing and refits; `Wind`, the wind's math on the CPU |
| `SDFShapes.swift`, `SDFVolume.swift`, `SDFBuffers.swift`, `Scene+Shapes.swift` | SDF shapes: their nodes, distances, boxes and surface triangles; meshes baked into distance grids; the shapes on the GPU (and their one-box structures); the SDF shapes scene |
| `Physics.swift`, `PhysicsCollide.swift`, `PhysicsCPU.swift`, `PhysicsGPU.swift`, `Scene+Physics.swift`, `Scene+Ragdolls.swift` | Physics: rigid SDF bodies, joints, particles and cloth (the world, its time and replays); shapes' samples and mass, contacts; the CPU's step (the reference); the GPU's buffers and passes, poses and cloth meshes; the physics scene; ragdolls and their scene |
| `PhysicsHair.swift`, `HairBSDF.swift`, `Scene+Hair.swift`, `Shaders/Hair.metal` | Hair and fur: guide strands (building, the CPU's steps, drawn strands), the hair BSDF on the CPU (tests), the hair scene, the BSDF and the strands' lights |
| `PhysicsSoft.swift`, `Scene+Soft.swift` | Soft bodies: their lattices and drawn surfaces (`SoftModel`), the tets' constraints on the CPU, the soft body scene |
| `PhysicsFlesh.swift`, `PhysicsRig.swift`, `PhysicsSkin.swift`, `Scene+Muscles.swift` | Muscles and skin: kinematic bodies and their pose table, flesh pinned to bones, muscles' fibres and activations (`MuscleSpec`); a character's rig and programme (`CharacterRig`); the sliding skin (`SkinShell`); the muscles scene |
| `MuscleAtlas.swift` | The écorché: a character's skin as a signed distance (`BodySurface`), the marks on its body (`BodyMarks`), its muscles sculpted on it (`MuscleAtlas.muscles`), their mesh and textures |
| `SkeletonAtlas.swift` | The écorché's skeleton: its bones built from the rig's joints out of round cones, ellipsoids and plates, their meshes and the grid of their distance the muscles are carved from |
| `VoxelGrids.swift`, `VoxelLOD.swift` | The grids as one-box structures per level, and a still scene's far baked plants' levels, picked as the camera moves and built into another instance structure in the background |
| `Terrain.swift` | The forest's ground: a noise heightfield, as a mesh and as a height function |
| `LightTable.swift` | Every light and emissive triangle as one alias table by power (sampled lights' candidates; GI with many lights) |
| `LightTree.swift` | The path tracer's many lights (more than 32) and MegaLights' far field: a bounding hierarchy over every light but the suns, drawn by importance at each point (`Shaders/LightTree.metal`), refitted as lights move |
| `FogNoise.swift` | The fog's tiling 3D density noise |
| `Atmosphere.swift` | The atmosphere's constants and sun transmittance on the CPU (the sun light's colour); HDR sky images, with their sun found and cut out |
| `FBXReader.swift` | Binary FBX: a memory-mapped reader that skips what isn't asked for and inflates arrays in place |
| `SkinnedCharacter.swift` | Characters and clips from FBX (skeleton, skin, retargeting, levels of detail), posing and skinning on the CPU, the cache file |
| `Crowd.swift` | The crowd's pose slots: what each plays at a time, and where its walkers are |
| `CrowdSkinner.swift` | The crowd's GPU buffers and per-frame dispatches, and the check against the CPU |
| `Scene+Crowd.swift` | The Crowd scene |
| `Scene+City.swift` | The City scenes: the streets, the buildings' meshes and materials, the sun or the moon |
| `CityPlan.swift` | The city's layout from its settings: street grid, districts, lots, lamps and trees, viewpoints |
| `Building.swift` | The building generator: what to build, a building's parts, plans (`Footprint`), tiers and massing, the detail limit |
| `Building+Facade.swift` | The facade grammar: storeys, bays, and the window, balcony, door, shop and loading-door tiles |
| `Building+Roof.swift` | Flat, gabled, hipped and mansard roofs, chimneys, and what stands on a flat roof |
| `BuildingStyle.swift` | The five styles: proportions, pieces and palettes a building draws from |
| `MeshBuilder.swift` | Quads, boxes, prisms, cylinders and balls with texture coordinates in metres, for generated meshes |
| `ProceduralTextures.swift` | The city's generated tiling textures and their cache files |
| `Showcase.swift` | The showcase's looks: per model of `Assets/`, its set, colours, particles, fog and lens; finding a model by name |
| `Scene+Showcase.swift` | The showcase scene: the model on its plinth, the rig, the seven sets, the particles, the camera framed from the model |
| `GLTFLoader.swift` | glTF 2.0 (`.glb` / `.gltf`) parsing: accessors, node hierarchy, metallic-roughness materials, images, punctual lights |
| `MaterialTextures.swift` | Whole textures, decoded at a capped size (when streaming is off or unsupported) |
| `TextureStreamer.swift` | Texture streaming: mip-chain caches, sparse textures, feedback, mapping and uploads |
| `MeshClusterizer.swift` | Clusters (≤128 triangles) by region growing, and cluster groups |
| `MeshSimplifier.swift` | Quadric half-edge-collapse simplifier with locked borders and seam-aware attribute handling |
| `VirtualGeometryBuilder.swift` | The cluster LOD DAG, cluster pages and the cache file format |
| `VirtualTracing.swift` | Virtual geometry in the top-level structure: the virtual instances' descriptors, each naming its cut's BLAS |
| `VirtualBLAS.swift` | Virtual geometry at run time (default): the cut per instance on the CPU, its triangles gathered, and Metal's BLAS built over them on a queue of its own |
| `Scene+VirtualMeshes.swift` | `addVirtualMesh`: a generated shape as virtual geometry, its DAG cached under a key (an ordinary mesh with virtual geometry off) |
| `Renderer+VGDebug.swift` | Virtual geometry's state for the Debug window, `vg_stats` and the benchmark's `vglab.json`: the report, the crosshair's probe, eviction |
| `GPUTypes.swift` | Structs shared with the shaders. Their layout must match `Shaders/Types.metal` |
| `ShaderSource.swift` | Joins the shader files into the one source the runtime compiler takes, with `#line` markers so a compile error names the file and line |
| `Shaders.metal` | The shaders' entry file: the header and the list of pieces, in the order they build on each other |
| `Shaders/*.metal` | All GPU code, one file per subject: `Types`, `Sampling`, `Intersect`, `Surface`, `Lights`, `Regir`, `LightSampling`, `LightTree` (the path tracer's many lights), `Fog`, `Sky`, `Trace`, `Glass`, `SampledLights`, `Reflections`, `Denoise`, `Output`, `Post` (the lens and the finish), `RadianceCascades`, `VirtualGeometry`, `Foliage` (the wind, and posing the plants' variants), `Crowd` |

## M1 / M2 Macs (history)

The renderer no longer runs on M1 and M2 (October 2026): every frame goes through Metal 4, whose ray tracing they lack. What follows is what was measured on them, kept for its numbers and its reasons. M1 and M2 have no ray tracing hardware, so Metal's intersector runs in software, and the ray budget is the main cost here. Until October 2026 this project's own BVH traversal beat it by 19–24% in the stress test (see "Removing the custom tracer" below). On M3 and later it runs in hardware: see "Hardware ray tracing, MetalFX's denoiser and Metal 4" below. Metal 4 with ray tracing needs M3 or later: on M1 and M2 the renderer stays on Metal 3.

* By default the frame is traced at 0.5× the window size in points and upscaled 3× (1280×800 points → 640×400 traced → 1920×1200). Press `-` or `=` to change the traced resolution, and **U** to change the upscale factor.
* MetalFX temporal upscaling works on M1. With path-traced GI, the default resolution setting costs about 6.0 ms of GPU time on an M1 Max (custom upscaler), against 43 ms for a native 1920×1200 frame and 11.5 ms for a 960×600 frame stretched to the window. The stretched frame matches or loses to the upscaled one on image quality. If the GPU or system doesn't support the MetalFX denoiser, the app renders at 0.75× without upscaling.
* With radiance-cascade GI (the default), the default frame costs about 2.4–2.8 ms with the custom upscaler (2.5 ms while the camera moves), against 3.0–3.1 ms with MetalFX. Only direct light goes through a denoiser in this mode.
* **Where the default frame's time goes** (M1 Max, per pass, serialized): upscaler 0.6 ms (0.7 while the camera moves; MetalFX takes 0.7–1.3 ms plus a 0.04 ms copy), trace 0.71, radiance cascades 0.61 (probes 0.07, trace 0.43, SH 0.01, resolve 0.11), shadow denoiser 0.25 (temporal 0.17, 3 filter passes 0.08), light map 0.10, composite 0.05, TLAS refit 0.04.
* **Shadow denoiser vs SVGF on direct light** (640×400, PSNR against a 4096-frame reference, `METALRENDERER_BENCH=shadow`):

  | | Static | Contact crop | Flicker | Moving | Camera move | GPU ms |
  |---|---|---|---|---|---|---|
  | SVGF (16-frame history) | 47.5 dB | 42.6 dB | 0.15 | 30.2 dB | 30.0 dB | 0.32 (RC mode) / 1.07 (4 passes) |
  | Shadow denoiser | **48.9 dB** | **43.0 dB** | 0.15 | **43.9 dB** | **43.1 dB** | **0.25** |

  SVGF's long history smears moving shadows, because motion vectors move surfaces, not shadows. The shadow denoiser's clamp fixes that, and filtering visibility rather than colour keeps the shading sharp.
* **Upscalers** (PSNR against supersampled native 1920×1200 frames, `METALRENDERER_BENCH=upscale`; "pan" = camera move over the frozen scene):

  | 3× from 640×400 | Albedo static | Flicker | Albedo moving | Camera move | Pan | Direct static | Direct moving | Pass |
  |---|---|---|---|---|---|---|---|---|
  | MetalFX temporal | 47.5 dB | 0.36 | 45.1 dB | 43.1 dB | **43.4 dB** | 42.7 dB | 38.7 dB | 0.7–1.3 ms + 0.04 copy |
  | Custom (TAAU) | **51.7 dB** | **0.05** | **45.8 dB** | **43.3 dB** | 43.2 dB | **43.6 dB** | **38.8 dB** | **0.6–0.7 ms** |
  | MetalFX spatial | 39.3 dB | 0.00 | 39.3 dB | 39.3 dB | 39.3 dB | 37.5 dB | 36.8 dB | ~0.3 ms + copy |

  | Custom vs MetalFX at other factors | Albedo static | Flicker | Albedo moving | Camera move | Pan | Direct static | Direct moving |
  |---|---|---|---|---|---|---|---|
  | 2× from 960×600 | +5.0 dB | 0.06 vs 0.23 | +0.8 dB | −0.4 dB | −0.4 dB | +0.8 dB | −0.2 dB |
  | 1.5× from 1280×800 | +4.5 dB | 0.09 vs 0.26 | +0.6 dB | −0.1 dB | −0.7 dB | +1.3 dB | +0.2 dB |

  The custom upscaler collects its own sharp samples over the jitter cycle, so still images converge to near-supersampled quality without MetalFX's shimmer. Motion took three fixes, each found by measuring:
  * **Lanczos-3 history resampling.** Re-sampling a moving history every frame blurs it a little each time. A 1D simulation of the upscaler showed Lanczos-3 leaves under half the edge error of Catmull-Rom. It costs 36 taps, so it's used only where the neighbourhood has detail; flat areas keep the 5-tap Catmull-Rom.
  * **A gentle motion cut, with a hard one at depth edges.** History is now kept through camera motion, except next to depth edges, where camera translation uncovers background (parallax) that the colour box can't tell from history.
  * **Dilation within about one input pixel.** Taking the closest surface's motion over the whole 3×3 dragged the foreground's motion 4–5 output pixels into the background. That background then fetched stale history and left trails behind edges.

  At 2× and 1.5× it still trails MetalFX by up to 0.7 dB in camera moves.
* **Comparing the GI methods** on an M1 Max, at the default setting (640×400 traced → MetalFX 3× → 1920×1200). PSNR is measured against the 8-bounce path-traced references (higher is better); GPU times are whole frames (`METALRENDERER_BENCH_SPLIT=0`) from short benchmark runs.

  | GI method | GPU ms | Static | Contact crop | Indirect only | Moving | Camera move | Flicker |
  |---|---|---|---|---|---|---|---|
  | Path traced, 2 bounces | 6.4 | 25.7 dB | 24.4 dB | 21.1 dB | 25.6 dB | 25.5 dB | 0.30 |
  | Path traced + light maps | 5.0 | 25.6 dB | 24.3 dB | 21.1 dB | 25.6 dB | 25.5 dB | 0.31 |
  | Radiance cascades | **3.0** | 36.1 dB | **34.7 dB** | 31.1 dB | 36.1 dB | 36.1 dB | **0.05** |
  | Radiance cascades, 4 px probes | 3.7 | **36.6 dB** | **34.8 dB** | **31.5 dB** | **36.6 dB** | **36.6 dB** | 0.05 |

  ReSTIR GI, measured later with the custom upscaler, scores 42.2 dB static and 38.8 dB indirect here (see "Indirect light (ReSTIR GI)").

  The path tracer's large error is mostly missing energy: in this white room, light keeps bouncing well past 2 bounces. Its image reaches only about 88% of the reference's brightness, while radiance cascades get multi-bounce light almost for free.
  * **Radiance cascades** have no temporal accumulation, so they follow moving lights best and barely flicker. Their probes are interpolated across edges, though, which can show as thin light or dark streaks along object edges.
  * All quality columns are measured on 640×400 frames without MetalFX.
* **Stress test** (M1 Max, radiance cascades and the custom upscaler 3× from 640×400 unless noted; whole-frame GPU ms, best of two `METALRENDERER_BENCH=stress` runs with `METALRENDERER_BENCH_SPLIT=0`). "Before" is one shadow ray per light with the TLAS rebuilt every 256 frames; the next row adds the 16-frame rebuild; "now" adds light sampling with reuse and the lighter spheres. All of these were measured with Metal's acceleration structures, before the custom ray tracer came (it took 1.9–3 ms off the busier rows until it was removed; see "The custom tracer against Metal's" below):

  | 400 objects | 1 light | 4 | 8 | 16 | 32 | 64 | 128 | 256 |
  |---|---|---|---|---|---|---|---|---|
  | Before | 5.3 | 7.6 | 10.1 | 17.3 | 33.3 | 49.0 | 90.4 | 190.1 |
  | + TLAS rebuild every 16 frames | 3.6 | 5.8 | 8.0 | 12.7 | 21.9 | 42.3 | 83.5 | 167.7 |
  | **Now** | **3.5** | **5.5** | **6.3** | **7.3** | **8.1** | **8.9** | **9.9** | **11.7** |

  | 32 lights | 0 objects | 100 | 400 | 1000 | 2000 | Path traced (400) |
  |---|---|---|---|---|---|---|
  | Before | 6.6 | 19.4 | 33.3 | 29.3 | 30.9 | 50.3 |
  | **Now** | **3.3** | **5.2** | **8.1** | **11.1** | **12.6** | **16.3** |

  * **The TLAS was degrading.** A refit keeps the tree built for where the objects were, and with 400 objects moving freely, rays got 35% slower over 256 frames of refits. Rebuilding every 16 frames traces as fast as rebuilding every frame, for the refit's median cost.
  * **Shadow rays no longer grow with the light count.** Choosing each pixel's lights still weighs every light, but that's arithmetic, not rays. It runs in its own kernel (`manyLightsKernel`): inside `traceKernel`, whose register use limits occupancy, the same loop cost 4× as much. The remaining growth from 8 to 256 lights is that loop (about 2 ms), the composite's loop over all lights (0.8 ms at 256) and the light maps.
  * **Merging static objects into one acceleration structure didn't help.** Baking every unmoving object into one mesh (one instance instead of one each) made rays about 25% slower: walls and pillars lose their tight, flat instance boxes, which the top-level tree culls cheaply, and their big triangles split badly inside one tree. Merging only the small static clutter was within noise (−0.5 to +0.2 ms over 400–2000 objects), so it isn't used. What did help: the stress scene's small spheres use 320 triangles instead of 1280, which traces 5–6% faster and looks the same at their size.
  * **Quality** (direct light only, 640×400, PSNR against references that trace every light for 1024 frames, `METALRENDERER_BENCH=stressq`, scored by `Tools/eval/stress.py`):

    | | 32 lights static | moving | flicker | 128 lights static | moving | flicker |
    |---|---|---|---|---|---|---|
    | One ray per light + shadow denoiser | 37.5 dB | 34.8 dB | 0.15 | 39.9 dB | 36.8 dB | 0.10 |
    | 1 ray per group + shadow denoiser | 37.5 dB | **35.6 dB** | 1.05 | 38.1 dB | 37.2 dB | 1.45 |
    | **1 ray per group + reuse (default)** | 36.7 dB | 35.3 dB | 0.72 | 37.4 dB | 37.2 dB | 0.94 |
    | 2 rays per group + shadow denoiser | **37.9 dB** | 35.5 dB | 0.52 | **39.9 dB** | **37.8 dB** | 0.66 |
    | 1 ray per group + SVGF | 35.4 dB | 29.2 dB | 0.36 | 37.0 dB | 30.6 dB | 0.37 |

    Sampled lights match tracing every light in motion and come close on still frames, but each group's visibility is now a fraction estimated from one 0/1 sample, so still frames flicker more. Two rays per group halve that, for about 4 ms. Reusing light picks (ReSTIR-style temporal resampling, `manyLightsReuseKernel`) cuts it by a third without more rays, for about 0.7 dB on still frames and 0.7 ms: each pick already follows the unshadowed light exactly, so reuse can't improve the distribution, but a pixel's pick no longer changes every frame. These lost:
    * ReSTIR's "visibility reuse" (dropping occluded picks, so reservoirs drift toward visible lights) cut flicker as much but darkened penumbrae and lagged: −3 dB still, −5 dB moving.
    * Weighing a random subset of 32 lights instead of all of them under-represents each pixel's brightest light: −7 dB at 128 lights.
    * Widening the shadow denoiser's history clamp lowers flicker but costs 2 dB everywhere.
    * **Vectors in place of arrays and run-time vector indices, where a loop over the lights surrounds them** (bit-identical images; whole frame, stress hall, 32 / 256 / 1024 lights):
      * `manyLightsKernel` kept each ray's pick in small arrays indexed by the ray, inside the loop over the lights. As the lanes of `float2` / `uint2` with `select`: −0.06 / −0.40 / −1.53 ms with one ray and no reuse, −0.03 / −0.89 / −3.47 ms with two rays.
      * The composite multiplied every light by `vis[its group]`. As `dot(vis, groupMask(group))` its pass is 7–12% cheaper; with the same for `manyLightsReuseKernel`'s per-group reads and writes, the default frame is −0.12 / −0.25 / −0.46 ms. (Walking each group's range of lights instead, with the visibility hoisted, gained only a third of that.)
      * The same changes did nothing where no such loop surrounds them: the trace kernel's per-light sums (exact lights) and GI's 4 cached light picks (`lightIllumCached`, whose 4-sample loop the compiler already unrolls).
      * ReSTIR's spatial kernels keep up to 8 neighbours' surfaces and reservoirs in arrays (about 1 KB per thread). Keeping only the neighbours' pixels and reading them again in the MIS loop was slower: ReSTIR DI +0.23 ms in the stress hall and +0.10 ms in the market, ReSTIR GI's spatial pass +11%. Halving the arrays changed nothing for ReSTIR GI. The arrays aren't what those kernels wait for.
  * **GI methods in the stress scene** (32 lights, 640×400, against an 8-bounce path-traced reference; GPU ms are whole frames at the default 3× upscaling):

    | | GPU ms | Static | Contact crop | Flicker | Moving | Camera move |
    |---|---|---|---|---|---|---|
    | **Radiance cascades (default)** | **8.1** | 25.5 dB | 28.0 dB | 0.79 | 25.3 dB | 25.3 dB |
    | Radiance cascades, 4 px probes | — | 27.4 dB | 29.9 dB | 0.69 | 27.1 dB | 27.1 dB |
    | Path traced, 2 bounces | 16.3 | **32.5 dB** | **35.0 dB** | **0.65** | **31.2 dB** | **31.2 dB** |

    ReSTIR GI scores 36.4 dB static and 35.8 dB moving here (see "Indirect light (ReSTIR GI)"). Radiance cascades, the best choice in the Cornell room, lose 7 dB to the path tracer here: their probes sit on a screen grid and are interpolated across the edges of hundreds of small objects. (Surfel GI, since removed, scored about 35.6 dB here for 10 ms.) Sampled lights cost the GI nothing: every method scores within 0.15 dB of its score with every light traced, and the path tracer gains 0.9 dB.
  * **Upscalers in the stress scene** (3× from 640×400, against supersampled 1920×1200 frames):

    | | Albedo static | Flicker | Albedo moving | Camera move | Direct static | Direct moving |
    |---|---|---|---|---|---|---|
    | Custom (TAAU) | **43.2 dB** | 0.96 | **35.7 dB** | **35.3 dB** | 35.1 dB | 31.4 dB |
    | MetalFX temporal | 41.8 dB | **0.33** | 34.9 dB | 34.7 dB | **35.6 dB** | **31.8 dB** |

    The custom upscaler stays sharper and better in motion, but on a still frame full of small objects it flickers three times as much as MetalFX (on the Cornell room it was 0.05). Objects narrower than an input pixel show up only in some jitter phases, so the colour clip, which trusts the current frame, removes them and they pop back later. Turning off the clip's history cut removes the flicker (0.21) but costs 1.2 dB static and 0.9 dB moving; dead zones and a min/max hull test traded the two without winning. MetalFX and FSR 2 protect such pixels with thin-feature "locks", which this upscaler doesn't have yet.
* **Kernel variants: a configuration's flags compiled in.** The big kernels ask the same questions every frame: are there specular materials, is this the path tracer or does a GI technique follow, is the sky a texture, is this ReSTIR pass the one that shades, do reflections follow whole paths. As tests of a uniform, both answers stay in the kernel. The renderer now makes a variant of the kernel for the answers in use, with them as Metal function constants (`flagOn` / `passOn` in `Shaders.metal`; `Kernel.fixedFlags` and `KernelVariants` in `Pipelines.swift`).
  * A variant is compiled in the background the first time a frame asks for it (about 0.3 s each, then Metal's shader cache has it). Until it is ready the frame runs the kernel's general pipeline, which reads the same flags from its uniforms, so changing a setting never stalls. Benchmarks wait for the variant instead.
  * Whole frames (`METALRENDERER_BENCH_SPLIT=0`, M1 Max, medians of 3 alternating rounds, `METALRENDERER_VARIANTS=0` against the default):

    | | General | Variants | |
    |---|---|---|---|
    | Cornell room, default | 2.87 ms | 2.84 ms | −1% |
    | Cornell room, path traced | 8.55 | 8.38 | −2% |
    | Cornell room, ReSTIR GI | 7.82 | 7.64 | −2% |
    | Stress hall, 32 lights, 400 objects | 8.85 | 8.58 | −3% |
    | Stress hall, 2000 objects | 13.12 | 12.65 | −4% |
    | Stress hall, path traced | 19.12 | 18.22 | −5% |
    | Misty hall, fog off (960×600) | 10.41 | 10.13 | −3% |
    | Emissive panels, fog (960×600) | 13.44 | 12.91 | −4% |
    | Spot lights, fog, 3× upscaled | 4.21 | 3.92 | −7% |
    | Night market, ReSTIR, 4096 bulbs | 19.19 | **17.77** | **−7%** |

  * What mattered is taking a ray cast out of a kernel, not the test itself:

    | Pass (per-pass timing) | What its variant leaves out | General | Variant |
    |---|---|---|---|
    | Trace, a technique does the GI and more than 4 lights (market, stress hall) | the bounce loop and the per-light shadow rays: only the primary ray is left | 0.94 ms | **0.71 ms** (−24%) |
    | Trace, path traced, more than 4 lights (stress hall) | the per-light shadow rays (the many-lights pass casts its own) | 12.09 | 11.36 (−6%) |
    | Trace, path traced, up to 4 lights (Cornell room) | nothing but a few tests | 6.95 | 6.80 (−2%) |
    | ReSTIR DI, 4096 bulbs | the temporal pass's visibility ray (off by default), the shading in passes that only merge | 10.44 | 9.58 (−8%) |
    | Reflections (emissive panels, fog) | the second bounce that only references follow | 6.21 | 5.77 (−7%) |
    | ReSTIR GI initial, 1 bounce | the second ray and the feedback lookup | 2.00 | 1.74 (−13%) |
    | ReSTIR GI initial, 2 bounces (default) | nothing but a few tests | 5.10 | 5.00 (−2%) |
    | Fog injection, many lights | the sky and blue-noise tests | 0.99 / 4.70 | 0.94 / 4.67 |

  * What didn't help: variants for flags that only guard a texture read or a clamp. ReSTIR GI's spatial pass, the cascades' trace and the mesh-light pass measured 0–1%, so they have none. A compiled-in bounce count for the path tracer measured the same as the uniform's.
  * The variants render what the general pipelines render: with `METALRENDERER_MATH=safe` (no reordering of arithmetic) all 225 images of ten benchmark suites match bit for bit with variants on and off (`stressq`, `restirq`, `restircheck`, `restirgicheck`, `marketq`, `gi`, `quality`, `lightcheck`, `fogcheck`, `skycheck`), and the general pipelines render exactly what the code before this change rendered (87 images of `stressq` and `gi`). Under the default fast math the two differ by rounding: at most 1 of 255 levels on most images, RMS about 0.005, plus a few pixels where a stochastic pick flipped.
* **Shader helpers instead of copies** (October 2026). The kernels had grown the same code in several places; it now lives in one helper each (the list, with where each is, is in `.claude/skills/performance/references/gpu-metal.md`, section 9):
  * the scene bundle a kernel builds from its bindings (12 copies; the kernels that only evaluate lights no longer bind geometry, and the fog kernels and the cascades' probe kernel lost bindings they never read), the sample stream's setup (7), the firefly clamp (6), the bounce direction mirrored above the triangle (4);
  * a point on an emissive triangle (4), the streaming weighted pick (6), the grid / table / sun candidate of an RIS loop (2 of 3: ReSTIR DI's draws its numbers in another order);
  * "is this the same surface?" with named tolerances, last frame's pixel of a pixel (3), the pixel that shows a path's hit (3), the disk neighbour and the pairwise MIS weights of the two spatial reuse passes, the edge-stopping weights of the two à-trous filters, the Karras split of the two tree builders (both since removed with the custom tracer).

  The helpers compute what the copies computed: with `METALRENDERER_MATH=safe` on both sides, all 224 images of eight benchmark suites (`stressq`, `restirq`, `gi`, `fog`, `marketq`, `speccheck`, `restirgicheck`, `vgdebug`) match the previous commit's bit for bit. Whole frames, three alternating rounds against the previous commit, median change over a mode's settings:

  | Mode | Settings | Median change | Range |
  |---|---|---|---|
  | `restir` | 22 | −0.01 ms | within the noise of the cascades' resolve pass |
  | `stress` | 15 | +0.02 ms | −0.03 … +0.35 ms |
  | `fog` | 43 | +0.01 ms | −0.24 … +0.14 ms |
  | `gi` | 36 | +0.03 ms | −0.09 … +0.30 ms |

  * In `gi`, the full-budget ReSTIR GI settings are 0.10–0.15 ms (1.2–1.9%) slower and the high-quality cascades 0.03 ms (1%), in every round. No helper accounts for it: putting any one back by hand, or all of a kernel's, leaves the frame within ±0.1 ms of where it was, forcing the helpers inline makes it slower (+0.21 ms), and the previous commit's shaders with one never-taken extra call in a kernel the benchmark doesn't even run are slower by the same 0.1 ms (1.2%). The helper files alone, with the old kernels, cost nothing (0.00 ms). So this is how the compiler's module-wide decisions fall for a given source, not a cost of a helper: expect any shader edit to move unrelated kernels by about 1%, and judge a change of that size against a control edit (`measuring.md`).
  * Left different on purpose, because making them alike changes images: next-event estimation at a path's hit (the path tracer, ReSTIR GI and the reflections take their branches in different orders; the cascades' and the path tracer's light-map branch draw 8 candidates and clamp, the others 4 and don't), the ambient fixed point (1024 in the cascades, 256 in ReSTIR GI), and a light sample's distance floor (1e-6 at surfaces, 1e-4 in fog). The two bottom-up fit kernels kept their own walk-up loops (device-scope fences around a coherent pointer); both went with the custom tracer.
* **Load time: the glTF parser and the BVH builder** (October 2026; M1 Max, the gallery's 11 models, 17.9M triangles):

  | Step | Before | After |
  |---|---|---|
  | Models parsed, virtual geometry on (the default) | 0.4 s | 0.2 s |
  | Models parsed, virtual geometry off | 0.7 s | 0.4 s |
  | The custom tracer's BLAS (since removed), virtual geometry off (9.7M nodes) | 2.1 s | 1.5 s |

  * The parser reads 32-bit float positions, normals and texture coordinates straight into their vectors (no intermediate array, no type test per component), and the index type is tested once, not per index.
  * The builder bins a node's primitives along the three axes in one pass instead of three (the trees: 1.6 s to 1.3 s), and each mesh's nodes are written to their own range of the node buffer in parallel (0.36 s to 0.12 s). The parallel loops that took a lock to store a result write to their own slot instead.
  * The BLAS was the same, byte for byte (a checksum of its nodes, triangles and roots against the old builder's), and the custom tracer's brute-force check found no mismatch in 50000 rays.
  * A range of more than 32768 primitives now builds its two halves at the same time, and `BVHTests` checks that the tree is the single-thread one, node for node (the builder now serves the distance fields and the clusters' trees). It doesn't show in the gallery, whose eleven meshes already keep every core busy; it is there for one big mesh (not measured yet).
  * What didn't help, and is not in the code: an exact split for nodes of up to 12 primitives without the bins (the same tree, the same 1.5 s). Keeping the boxes in tree order, so a node reads a contiguous range, measured the same as reading them through the index array.
  * Metal now builds the meshes' structures; the custom tracer's BLAS, 1.5 s of a 2 s load with virtual geometry off, went with it.

* **Per-frame CPU: what a frame repeats** (October 2026; M1 Max, each measured with a timer around the code itself, in µs per frame over 100 frames, since the benchmark's `cpu` column moves by 0.1–0.2 ms from run to run):

  | Change | Where | Before | After |
  |---|---|---|---|
  | The scene's resources are declared once per encoder, not at every dispatch that traces | Night market, ReSTIR, 11 scene binds per frame | 34 µs | 18 µs |
  | Clusters mode's page table is copied to a frame slot only when it changed, the resident count is kept instead of recounted, and nothing is sorted when nothing was requested | gallery, `METALRENDERER_VG_MODE=clusters` (since removed), 40104 groups, settled view | 50 µs | 1.2 µs |

  * What a bind still costs is its ten `setBuffer` calls: those stay, because the kernels in between use the same indices for their own buffers.
  * On an M4 Max (October 2026, release, the `cpu` column, median of 3 alternating rounds), from a Time Profiler run of each:
    * **Forest (Metal 3): 0.99 → 0.47 ms static, 1.91 → 1.37 ms moving 3x.** Every encoder that traces declared the plants' structures from a list made anew, and adding a `[MTLAccelerationStructure]` to a `[MTLResource]` checks each element's protocol conformance. PlantTracing keeps the list per frame slot. Metal 4 declares less per encoder: 0.26 → 0.19 ms static.
    * **Crowd, 131072 characters: 3.70 → 1.72 ms** (Crowd above).
    * Whole frames don't change (GPU-bound) and the images are the same. Split mode's `wind` pass reads 2.02 → 1.71 ms of GPU in the moving forest, which the whole frame doesn't show.
    * `Tools/perf/hotcalls.py` checks that the walkers' and the records' loops stay free of runtime calls (performance skill).
    * **Virtual geometry's build (first load): twice as fast.** One gallery model (1.87 million triangles, all its levels) in 4.05 → 2.08 s (dev build, best of 3, two alternating rounds). The clusterizer kept a cluster's vertices in a `Set`, hashed at every test: half its time; they are marks in an array now (`vertIn`, by the vertices' dense numbering), and the same clusters come out. The simplifier's steps were local functions over local arrays, each access a runtime exclusivity check, and each neighbour list, link test and copy map a new set or dictionary; they are a struct's methods now (`MeshSimplifier.Group`), its scratch lists reused. Its neighbours come in the order they are met instead of a set's, whose order changes from run to run: the builder now makes the same meshes every time (two runs of main's differed in 58 of 60 levels' counts), and the gallery from fresh caches differs from main's as much as two of main's own builds differ (RMS 5.4–7.1 against 5.6–7.1).
  * What didn't help: one staging buffer per frame slot and one pair of encoders per frame for the texture streamer's uploads, in place of a buffer and two encoders per texture. The streamer's CPU time over a gallery run (49 MB uploaded in 234 levels) was 9.4 ms before and 9.9 ms after, so it kept its simple form.
  * Threadgroup sizes are now looked up by `Kernel` instead of by a name string (too small to measure: a tidier table). `METALRENDERER_TG` names a kernel by its `Kernel` case, capitals and spaces aside (`trace=16x8`, `restir gi initial=8x8`).
  * Images are unchanged (`stressq`, `marketq`, `vgdebug`). In clusters mode 12 of `vgdebug`'s 18 views can be compared: the triangle and cluster colourings and the traversal cost there follow the order the GPU hands out cluster slots in, and differ between two runs of the same build.

* **Small GPU items that measured nothing** (October 2026). Seven ideas from the code audit, each tried as a copy of the shaders against the current ones with the same binary (`METALRENDERER_SHADERS`), whole frames, five alternating rounds (the same shaders against themselves: 0.00–0.02 ms). None is in the code:

  | Idea | Tried | Whole frame |
  |---|---|---|
  | A smaller traversal stack (the custom tracer's) | 48 and 128 entries instead of 64 | ±0.03 ms (stress hall, 8.6–18.3 ms frames) |
  | | 32 entries | +1.8 to +3.5 ms: 20% slower |
  | Trace's writes that a later pass overwrites | no indirect write with the cascades or ReSTIR GI, no direct write with ReSTIR | −0.01 ms (cascades), ±0.05 ms (ReSTIR) |
  | The sky's ambient light, computed once | a constant in place of the two sky samples (the most it could save) | 0.00 ± 0.01 ms (fog scenes) |
  | One atomic add per SIMD group | `simd_sum` in the cascades' SH pass, instead of four adds per probe | 0.00 ± 0.02 ms |
  | The filters' normal weight | 6 or 7 squarings in place of `pow(x, 64)` and `pow(x, 128)` | −0.10 to +0.27 ms, no pattern |
  | The filters' colour sums in `half` | à-trous and the shadow filter | −0.06 to +0.02 ms |
  | The temporal pass's fallback for new pixels | removed (the most a cheaper one could save) | 0.00 to +0.06 ms |

  * The stack's result is the one worth remembering: 64 entries cost nothing over 48, and below some size the compiler handles the array differently and every ray pays. What the audit was right about is that a full stack skips a subtree silently, so the custom tracer's counters counted those pushes, until it was removed. No scene had any: the stress hall, the market at 16384 bulbs, and the gallery in each of its three geometry modes.
  * The per-pass columns suggested gains the frame didn't have (the SH pass read 0.06–0.11 ms faster with `simd_sum`): when passes are timed apart, a pass's time includes how it sits between its neighbours.
  * ReSTIR GI frames came out 0.10–0.12 ms faster without trace's indirect write, and the path-traced ones 0.27 ms slower with the squarings: both are the frame's two states (see the shader helpers' note), which an edit flips, not the edit's own cost.
  * Not tried: one atomic per SIMD group in virtual geometry's cut. The cut and its tree build together are 0.3 ms of a 20–37 ms frame, in the non-default clusters mode.

* **Launch: the first frame after a quarter of a second** (October 2026; M1 Max, time from the process's start, the line `Launch: …` the app prints):

  | | Window | First frame |
  |---|---|---|
  | Before | 0.17 s | 1.15 s |
  | After | 0.15 s | 0.24 s |
  | Before, after a shader edit | 2.66 s | 3.65 s |
  | After, after a shader edit | 0.15 s | 2.80 s |

  * The blue-noise tile took 0.5 s to generate inside the first frame, on every launch. It is now read from a cache file (64 KB); on the very first launch it is generated in the background, and until it is in, sampling is white noise through the general pipelines (so no kernel variant is compiled for those frames).
  * The settings panel takes 0.35 s to lay out. It is now built after the first frame instead of before it.
  * The shaders compile in the background (`startCompilingShaders`): the window is up at once, and the scene, the textures and the noise are prepared meanwhile. Metal's cache makes that 2 ms on an ordinary launch; after a shader edit it is 1.9 s for the source and 0.6 s for the pipelines, which is what is left of the 2.8 s. A failed compile no longer stops the app.
  * The fog's noise (50 ms) and an HDR sky image (a few hundred ms to decode) are made in the background too: the fog appears a few frames late, the sky shows its constant colour (or the image at its last exposure) until the image is in. Benchmarks do all of this up front, so their frames are the same as before (`quick`, `stressq`, `skycheck`, `fogcheck`: identical images).

* **Direct specular was counted twice with the shadow denoiser** (fixed October 2026). With the shadow denoiser, the composite adds the analytic lights' direct specular (exact GGX × the denoised visibility), and the reflection pass is meant to leave it out. But only the composite's uniforms carried the shadow-denoiser flag, so the reflection pass kept adding its own sample of the same light: highlights of lights on glossy surfaces came out too bright, and the pass cast a shadow ray per pixel for it. The flag now reaches every kernel of the frame. `METALRENDERER_BENCH=speccheck` (direct light only, against an accumulated reference, `Tools/eval/specular.py`):

  | Shadow denoiser path | Brightness / reference | PSNR |
  |---|---|---|
  | Studio (area lights) | 1.04 → **1.00** | 39.2 → **50.8 dB** |
  | Stage (spot lights) | 1.02 → **1.00** | 43.9 → **46.8 dB** |
  | Garage (tube lights) | 1.05 → **1.00** | 38.9 → **49.9 dB** |

  The gallery close-up gains 0.1 dB with cascades, 0.5 dB path traced and 1.1 dB with ReSTIR GI. Without the extra ray the reflection pass is 11–33% faster where lights are analytic: whole frames 10.08 → 9.28 ms in the Misty hall (fog off, 960×600), 6.83 → 6.01 ms in the garage and 3.93 → 3.75 ms on the stage (3× upscaled, fog), measured after the variants table above. ReSTIR and SVGF direct light were not affected, and scenes without specular materials render bit for bit as before.
* **Highlights were dark without the shadow denoiser** (SVGF on direct light, or no denoiser; fixed October 2026). There the reflection pass adds the lights' direct specular from one sampled light. It picked that light by its *diffuse* light at the pixel, so a light with a strong highlight but little diffuse light there had a small pdf, its samples came out several times too bright, and the pass's firefly clamp cut them: the highlights lost energy, and what was left was noisy. Now the light is picked by its specular light (`pickLightSpecular`), and the sample is that analytic specular × the shadow ray's visibility, which is what the composite adds with the shadow denoiser. A sample can't exceed the lights' summed specular, so the direct term is no longer clamped; the clamp stays on the reflection ray's light. `METALRENDERER_BENCH=speccheck`, SVGF path:

  | | Brightness / reference | PSNR |
  |---|---|---|
  | Studio (area lights) | 0.94 → **1.00** | 32.7 → **48.4 dB** |
  | Stage (spot lights) | 0.97 → **1.00** | 40.4 → **45.4 dB** |
  | Garage (tube lights) | 0.98 → **1.00** | 39.9 → **49.3 dB** |

  With `METALRENDERER_DENOISE=shadows=0` the gallery gains 0.2–1.3 dB and its close-ups flicker a quarter less (0.54–0.58 → 0.39–0.47). The pass costs the same (−8% to +4% per scene). References keep the old sampling, exact for spheres and spots, and render bit for bit as before; so does everything with the shadow denoiser.
  * What didn't do as well: only moving the direct specular out of the clamp (44.5, 43.6 and 48.7 dB, with visible fireflies on the stage), or clamping it at 4× like the other direct-light samplers (43.9, 43.3 and 46.6 dB). The pick was the problem; the clamp only showed it.
* **Removing the custom tracer** (October 2026). The project's own BVH traversal, the "custom tracer" (a two-level BVH whose moving instances' top-level tree was rebuilt on the GPU every frame as an LBVH, with the plants' assemblies as a third level), is gone, and with it `METALRENDERER_RT`, `_RT_CHECK`, `_RT_BUILD`, `_VG_BLAS`, `_BLOCK_PART`, the settings panel's "Ray tracing" and the `rt` benchmark mode. Metal's acceleration structures answer every ray query, and what only the custom tracer had now runs on them: virtual geometry (a BLAS per instance over its cut), the plants' assemblies with their wind and leaf fall, and leaf cards. Measured on the M1 Max (software ray tracing), whole frames (`METALRENDERER_BENCH_SPLIT=0`):

  | | Metal's tracer | Custom tracer, before |
  |---|---|---|
  | Gallery, VG 1 px, direct light, still (640×400) | **6.8 ms** | 9.0 ms |
  | Gallery, VG 1 px, cascades, still | **8.3 ms** | 10.3 ms |
  | Gallery, VG 1 px, path traced, close-up | **17.7 ms** | 26.6 ms |
  | Forest, default shot (cascades, 3× from 640×400, wind 0.4) | 53.3 ms | **46.0 ms** |
  | `forestcheck`, assemblies (960×600) | 69.8 ms | **65.6 ms** |
  | `forestcheck`, leaf cards (960×600) | 223 ms | **83 ms** |

  * **Virtual geometry**'s frames are 19–33% shorter on Metal's tracer, which draws the custom tracer's pictures (RMS at most 0.85 of 255 levels, 0.03 on the albedo). Its BLASes, not compacted, take about twice the memory (107 against 53 MB for 418k triangles), and the first, synchronous builds are slower (350 against 50 ms).
  * **The clusters mode** (`METALRENDERER_VG_MODE=clusters`, since removed) draws the same pictures (the albedo identical) but takes 43–54 ms a frame against the BLAS mode's 7–8: in software ray tracing every cluster box a ray meets goes back to the shader.
  * **The forest** is 16% slower in the wind: posing the variants and refitting the 232 the plants name is about 11.6 ms of the GPU's frame. Without wind it takes 42.2 ms, and with the plants baked and still, as Metal's tracer had them before, 27.2 ms.
  * **Leaf cards** are 2.7 times as slow: every card triangle a ray meets goes back to the shader for its alpha test.
  * **The open world's start** draws the custom tracer's picture (RMS 0.56 of 255).
  * All of this is the M1 Max's. The M4 Max (hardware ray tracing, and Metal 4's) still has to be measured; there a hand-over to the shader costs differently again (see "Voxels" under "Generated plants").
* **The custom tracer against Metal's**, before the custom tracer was removed (M1 Max, stress scene, 32 lights, moving, custom upscaler 3× from 640×400).
  * Whole frames (`METALRENDERER_BENCH_SPLIT=0`, two alternating runs each):

    | | Metal | Custom |
    |---|---|---|
    | Cornell room, default | 2.40–2.45 ms | 2.34–2.52 ms |
    | Stress, 2000 objects, radiance cascades | 12.59 ms | **9.60 ms** |

  * Per pass (the `rt` benchmark mode, since removed), Metal → custom:

    | Pass | 400 objects | 2000 objects |
    |---|---|---|
    | Path-traced trace (primary ray + 2 bounces + NEE) | 9.40 → **6.72 ms** | 16.41 → **10.65 ms** |
    | Many-light shadow rays | 4.55 → **3.38 ms** | 7.76 → **4.98 ms** |
    | Radiance-cascade trace | 1.37 → **1.21 ms** | 2.41 → **1.80 ms** |
    | Light maps | 0.56 → 0.54 ms | 1.05 → 0.99 ms |
    | Top-level tree | 0.07 → 0.08 ms | 0.08 → 0.12 ms |

  * Quality (`METALRENDERER_BENCH=stressq`): every direct-light, GI and upscaler score is within ±0.2 dB of Metal's.
  * Paused frames differ from Metal's by RMS 0.02–0.3 of an 8-bit level. The few larger differences are soft-shadow pixels where an any-hit shadow ray reports a different occluder, which shifts the penumbra estimate.
  * What mattered, in order:
    * **One loop for both levels.** Nesting the per-instance bottom-level loop inside the top-level loop let SIMD lanes in different levels wait on each other. Merging them (entering an instance pushes a marker and switches the ray to object space; popping the marker switches back) almost halved closest-hit cost: path-traced trace 12.97 → 6.73 ms at 400 objects. Before that, the custom tracer was 35% *slower* than Metal on closest hits.
    * **Static objects stayed instances** in their own tree, built once, as with Metal (merging them into one mesh loses the walls' tight boxes).
    * **Lights that stay in place are static too.** A light says what of its pose changes (`Scene.LightMotion`: animated, scale only, constant), and only an animated light's shape is a moving instance. In the Night market that leaves 140 of 17329 instances in the per-frame tree at 16384 bulbs: the tree build drops from 0.29 to 0.07 ms, the whole frame by 0.30 / 0.38 / 0.62 ms at 1024 / 4096 / 16384 bulbs, and the CPU's work per frame from 0.63 / 0.86 / 1.73 to 0.37 / 0.43 / 0.64 ms (the `cpu` column; the images are bit-identical). The static shapes got their own tree next to the geometry's, under one root: shadow and GI rays skip it there by its mask. One tree over both cost those rays 0.5 ms at 16384 bulbs, because the SAH then splits the geometry around the bulbs.
  * What didn't help:
    * Skipping postponed subtrees that start beyond the closest hit (a second stack of entry distances) cost 15%: the extra stack traffic outweighs the boxes it skips.
    * A smaller stack (32 entries) changed nothing.
    * Bigger leaves (a higher SAH traversal cost) were 2–4% slower.
    * A watertight triangle test (Woop et al.) was 30% slower and changed no image. The upscaled moving frames that differ from Metal's along silhouettes come from depth and motion differing in the last float bits, which the upscaler's depth-edge and clip decisions amplify; native frames match bit for bit.
    * An SAH-built moving-object tree (`METALRENDERER_RT_BUILD=cpu`, since removed) traced only 4–7% faster than the GPU LBVH.
    * Writing the per-frame instance and light records straight into the shared buffers (to skip a copy) cost the GPU 0.35 ms a frame at 16384 moving lights (M1 Max): records written one by one stay in the CPU's caches. The renderer keeps the lights in an array of its own, rewrites only what moved, and copies it to the frame's buffer in one go. The instance records have been written straight in again since the crowd (a copy of 131072 walkers' records would be 27 MB a frame), only the moving ones, in parts on every core; on an M4 Max that costs nothing measurable (`restir` at 16384 lights and the market at 16384 bulbs: the same whole frames as before the parts, ±0.01 ms).
    * Relaxed instead of fast shader math (`METALRENDERER_MATH=relaxed`) renders the same images and costs 0.2 ms a frame in the stress hall, so fast math stays; the shaders test for "no hit" with a comparison (`isFar`) that fast math can't fold away.
* MetalFX's built-in denoiser (`MTLFXTemporalDenoisedScaler`) also runs on an M1 Max under macOS 27, but it costs 4.2 ms at 640×400 → 1920×1200. That's more than this project's SVGF denoiser plus the temporal scaler it would replace (about 1.5 ms together). It is now the only upscaler; the next section has its numbers on an M4 Max.

* **glTF gallery** (11 Tripo models, 17.9M triangles, 67 textures of up to 4096², M1 Max, 640×400; `METALRENDERER_BENCH=gallery`, `Tools/eval/gallery.py`).
  * Virtual geometry against full-detail meshes, same scene, on the custom tracer (since removed; GPU ms per frame; Metal's tracer takes 19–33% less with virtual geometry, see "Removing the custom tracer" above):

    | | Full detail | VG 1 px | VG 2 px |
    |---|---|---|---|
    | Triangles traced | 17.9M | 0.4M (overview), 1.1M (close-up) | 0.18M |
    | Geometry memory | ~1.5 GB (BLAS + vertex buffers) | 40 MB (overview), 108 MB (close-up) | 18 MB |
    | Overview, direct light | 4.33 | 4.09 | 3.81 |
    | Camera fly-through (3× upscaled) | 16.63 | 17.54 | — |

    About the same speed, at 3–4% of the memory (Metal's uncompacted BLASes take about twice the custom tracer's trees). The cut updated in the background in 30–150 ms when it changed (the fly-through rebuilt 900 instance BLASes). Quality: the cut is crack-free and looks the same. Against path-traced references it scores 29.7 dB at 1 px, 31.5 dB at 0.5 px and 35.0 dB at full detail on the overview; the single sample per pixel makes texture detail alias, so sub-pixel geometry changes cost dB there (blurred 4×4, VG 1 px and full detail agree to 41 dB).
  * PBR against the path-traced references (close-up, full detail): 30.8 dB with cascades, 31.6 dB path traced. Average colour per region matches within 0.5% on the glossy floor, 1–3% on the steel plinths, about 5% on the bronze owl. The reflection pass costs 0.4 ms on a still frame and 0.6–1.0 ms in motion.
  * Texture streaming: 14 MB resident from the overview and 46–65 MB close up, against 2.6 GB for all levels (or 711 MB capped at 2048). Images match fully resident 4K textures at 56–77 dB. Uploads are capped at 48 MB per frame.
  * What mattered:
    * **One SAH tree per model over the cut, not a tree of clusters.** The first runtime selected the cut on the GPU, streamed cluster groups into a 768 MB pool (buddy allocator, LRU, Nanite's residency rules) and built a per-frame LBVH over the selected clusters, each with its own little BVH. It worked (`METALRENDERER_VG_MODE=clusters`, later a box structure over the cut's clusters, built every frame, whose ray queries walked each cluster's own BVH; removed in October 2026) but traced 2× slower than full detail on the custom tracer, and was about 6× slower than the BLAS on Metal's in software. Rays visit 8.6 nodes per ray inside models instead of 3.8, because cluster boxes overlap. Splitting the tree per instance to drop the per-cluster transform changed nothing, and an offline SAH over the same clusters would only save 15%.
    * **Simplification that keeps going:** locking only group borders (not the mesh's own open edges), letting seam and border vertices slide along their seams, a relaxed pass across UV seams for fragmented Tripo atlases when the strict one gets stuck, passing stuck groups up a level, and filling clusters spatially. That took the DAG from 883 root groups per model (full-detail fragments, always drawn) to one 366-triangle root, and the cut from 62k clusters to 3.9k.
    * **Texture levels from the largest UV stretch** (as GPUs do) and a histogram instead of a minimum: UV slivers and close self-reflections had asked for 4K mips of models 100 px tall (600 MB resident instead of 14).
  * In close-ups, Metal's intersector on the full-detail meshes was about 12% faster than the custom tracer with virtual geometry (11.1 vs 13.7 ms); from the overview, and in the stress scene, the custom tracer was faster.

## Hardware ray tracing, MetalFX's denoiser and Metal 4

What the GPU and the system can do is checked at launch (`Capabilities.swift`):

* **Ray tracing: Metal** (required: a GPU without it is refused). Metal's acceleration structures and intersector, which M3, A17 Pro and later traverse in hardware. Until October 2026 it was an option next to this project's own BVH, the default then. On macOS 26 the per-mesh structures are built for fast intersection (`MTLAccelerationStructureUsage.preferFastIntersection`) and compacted.
* **Upscaler: MetalFX denoiser** (macOS 26; the only upscaler since October 2026). `MTLFXTemporalDenoisedScaler` takes the raw 1-sample light, linear and unbounded, with the albedo, the normals, a specular albedo and the roughness to guide it, and returns it denoised at the output resolution. It stands in for SVGF and the upscaler; `tonemapKernel` then applies the exposure and the tone curve.
* **Frame interpolation: MetalFX frame interpolator** (macOS 26, `MTLFXFrameInterpolator`): without it the option is off (see "Frame interpolation" above).
* **Graphics API: Metal 4**, the only one (macOS 26, an M3 or later). Until October 2026 Metal 3 was the default and Metal 4 an option (`METALRENDERER_API`); the Metal 3 frames went then, and with them M1 and M2 ("What stays on the Metal 3 queue", below). The kernels run through Metal 4's command model (`Metal4Backend.swift`): an `MTL4CommandQueue`, command buffers reused with an allocator per frame slot, one unified compute encoder for dispatches, blits and TLAS updates, bindings through an argument table, a residency set in place of `useResource`, explicit barriers, pipelines from `MTL4Compiler` and MetalFX's Metal 4 scalers. The residency set drops what no frame has declared for 600 frames (and, eight frames after a scene is replaced, what no frame has declared since), so everything a kernel reaches through an argument buffer is declared every frame, the streamed textures included (they are placement-sparse textures, each its own allocation next to the heap). `METALRENDERER_RESIDENCY_LIFE=<frames>` shortens the 600, so that a resource nobody declares shows in a run of a thousand frames (`METALRENDERER_RESIDENCY_LIFE=16 METALRENDERER_SHOT_FRAMES=1000`): the frame that reaches it after it was dropped faults, and the log says which command buffer failed.

Measured on an M4 Max (macOS 26.5, 640×400 traced → 1920×1200, moving frames, rendered into a texture rather than the window's drawables).

**Whole frames**, GPU ms (`METALRENDERER_BENCH=hwrt METALRENDERER_BENCH_SPLIT=0`, two runs within 0.05 ms of each other), measured when the mode still compared the custom BVH (since removed) and three outputs (now only MetalFX's denoiser is left):

| Scene, GI | Output | Custom BVH | Metal (hardware) |
|---|---|---|---|
| Cornell, path traced | SVGF + custom upscaler | 1.93 | **1.31** |
| | SVGF + MetalFX temporal | 2.33 | 1.70 |
| | MetalFX denoiser | 3.04 | 2.41 |
| Cornell, radiance cascades | SVGF + custom upscaler | 1.00 | **0.78** |
| | SVGF + MetalFX temporal | 1.39 | 1.10 |
| | MetalFX denoiser | 2.46 | 2.26 |
| Stress hall (400 objects, 32 lights), path traced | SVGF + custom upscaler | 4.52 | **1.90** |
| | SVGF + MetalFX temporal | 4.94 | 2.29 |
| | MetalFX denoiser | 5.47 | 2.90 |
| Stress hall, radiance cascades | SVGF + custom upscaler | 2.78 | **1.35** |
| | SVGF + MetalFX temporal | 3.19 | 1.69 |
| | MetalFX denoiser | 4.08 | 2.68 |

* **Hardware ray tracing wins everywhere here**: frames are 22–32% shorter in the Cornell room and 51–58% shorter in the stress hall (the trace pass alone: 2.24 → 0.63 ms). On the M1 Max the custom BVH was 19–24% ahead.
* **MetalFX's denoiser costs 1.0–1.5 ms more** than what it replaces: 1.75 ms for its pass with the tone map, against 0.25 ms for the custom upscaler plus about 0.5 ms for the denoisers it replaced (SVGF and, when measured, the direct light's). It also takes 0.2 ms of CPU time per frame to encode (the others: 0.03–0.06 ms).

**Image quality** (`METALRENDERER_BENCH=hwrtq`, `Tools/eval/hwrt.py`, on Metal's tracer; PSNR against supersampled references, flicker in 8-bit levels between two frames of a still scene):

| Scene | Output | Static | Flicker | Moving | Camera move |
|---|---|---|---|---|---|
| Cornell | SVGF + custom upscaler | **38.2 dB** | 0.29 | **36.7 dB** | **36.6 dB** |
| | SVGF + MetalFX temporal | 38.0 dB | **0.25** | **36.7 dB** | 36.6 dB |
| | MetalFX denoiser | 34.6 dB | 1.16 | 32.1 dB | 32.8 dB |
| Stress hall | SVGF + custom upscaler | 35.8 dB | 1.33 | **32.5 dB** | **32.2 dB** |
| | SVGF + MetalFX temporal | **35.9 dB** | **0.31** | 32.4 dB | 32.1 dB |
| | MetalFX denoiser | 30.0 dB | 1.46 | 28.1 dB | 28.3 dB |
| Gallery | MetalFX denoiser | 30.1 dB | 0.97 | 29.9 dB | 28.5 dB |

* MetalFX's denoiser is 3.4–5.9 dB behind and flickers more on a still frame. Its edges are sharp and well anti-aliased; what it loses is in the shading: soft shadows and smooth walls come out with low-frequency ripples, and fast-moving objects keep some speckle. SVGF's direct light had an advantage it can't have: the direct-light denoiser removed in November 2026 filtered visibility only and multiplied it onto exact, unshadowed light.
* Tried for it and scoring the same (within 0.2 dB): a fixed exposure texture instead of auto exposure, and a denoise-strength mask over the sky and the emitters. Its view matrices make no difference at all on macOS 26.5. The jitter's sign, the motion vectors' sign and the reversed depth all matter (1–6 dB when wrong), and match the temporal scaler's.
* Given since: the specular hit distance (October 2026, M4 Max; the gallery row above was measured then, with it, and scores the same without it within 0.02 dB). Not tried: the transparency overlay (fog), which the scenes scored here don't exercise.
* **Near-mirrors come out soft.** The `area` scene's chrome cube (metal, roughness 0.05) against the path tracer at 1920×1200 (M4 Max, October 2026):

  | Output | Traced at | Cube | Floor's reflections | Whole frame | GPU |
  |---|---|---|---|---|---|
  | MetalFX 3× (default) | 640×400 | 28.1 dB | 36.4 dB | 34.6 dB | 2.7 ms |
  | MetalFX 2× | 960×600 | 30.1 dB | 36.7 dB | 35.3 dB | — |
  | MetalFX 1.5× | 1280×800 | 31.7 dB | 37.5 dB | 36.1 dB | 7.8 ms |
  | MetalFX 1× (denoising only) | 1920×1200 | 31.9 dB | 37.7 dB | 36.5 dB | 15.6 ms |
  | SVGF, native | 1920×1200 | **39.2 dB** | **43.1 dB** | **39.1 dB** | 9.0 ms |

  From 1.5× up the reflected sphere and box are right, without 3×'s blotches and the stripes on the gold; what stays is MetalFX's own softening, 7 dB behind SVGF on the cube at the same size (its pass alone took 9 ms at 1×, so 1× was tried and not kept: the app's factor 1 is SVGF). Nothing MetalFX is given changed it at 3×: the reflected surface's albedo in the specular guide (28.2 dB), 4 or 32 light samples at the reflection's hit instead of 1, which clears its input's noise (28.5 dB), a roughness guide of 1 or the specular albedo as diffuse albedo (no better), the hit distance (the same; the stripes are there without it). Nor its denoise-strength mask over them (roughness under 0.06, fading out by 0.15): those pixels come through as traced, grain and all, and with 4 light samples at the reflection's hit the cube scored 28.7 dB and the glossy floor's reflections fell from 36.4 to 25.3 dB.

**What stays on the Metal 3 queue.** Every frame is Metal 4's, but some work has no working Metal 4 form on macOS 27 and goes through a Metal 3 command queue. Inside a frame it is an *interlude* (`Metal4Frame.interlude`): a Metal 3 command buffer between two of the frame's, on the interludes' own queue, committed only once the Metal 4 work before it is done or has failed (committed earlier, it hung the GPU now and then: `.claude/notes/metal4-hang-handoff.md`; committed after a fixed 2 s, it waited on the GPU behind a slow pass and timed out). A failed Metal 4 command buffer signals the interlude after it itself, and an interlude that fails gets its queue made again: macOS ignores every later submission to a queue whose command buffer timed out, and every frame's interludes failed from then on. Each costs about 0.15 ms of idle GPU. Move each over as its Metal 4 form becomes reliable:
* **MetalFX's denoising scaler.** Metal 4's (`METALRENDERER_MFX4=1`, macOS 27) timed out in the first frames of a big scene after a switch: see below.
* **MetalFX's frame interpolator**, when it runs: it has no Metal 4 form.
* **Refits of the structures that deform** (`PrimitiveRefit`: the cars' panels, the crowd's poses, the water's near patch), and the builds that come with them (virtual geometry's clusters, the terrain's sectors, displaced meshes). On macOS 27.0.1 a Metal 4 refit of a structure Metal 3 built lost its triangles, and one of a structure Metal 4 built came out stale after a change of scene (`ComputePass.swift`). Tried again for the cars on macOS 27.0 (M4 Max, October 2026): each car structure built by Metal 4 in the frame first, then refitted there, still lost the car's body from the first refit (the 1-car laps: its wheels alone). Built by Metal 4 every frame instead, the cars draw right, but the pass takes 6.1 ms against the interlude's 0.77.
* **The 3D mipmaps** (the clouds' noise, made once): the frame's mip kernels do 2D and array textures.
* **Outside the frames:** a scene's structures, built in the background (`SceneBuffers`, `VirtualTracing`, `VoxelLOD`, the water's), the material textures' uploads and the streamed textures' first-load mip chains, and the editors' own GPU work (the painter, the material engine).

**What dropping Metal 3 cost** (M4 Max, macOS 27, release, whole frames with `METALRENDERER_BENCH_SPLIT=0`, medians of 3 alternating rounds; main's default Metal 3 frames against Metal 4's, October 2026): upscaled frames are about 0.3 ms slower, the MetalFX scaler's interlude (its Metal 4 scaler is opt-in: above). The default look 2.27 → 2.55 ms, a camera move 2.22 → 2.53, path traced 2.42 → 2.69, the open world's flight at 3x 4.79 → 5.32; at 0.75x without MetalFX 2.29 → 2.30. The moving forest at 3x is faster, 7.10 → 6.58 ms (its CPU 1.13 → 0.66 ms): its refits and mips run in the frame's encoder. A Metal 4 scaler that doesn't hang would win the 0.3 ms back.

**Metal 4 against Metal 3** (`METALRENDERER_BENCH=api`, before the Metal 3 frames were removed, measured when it still ran both tracers and all three outputs): the frames are bit-identical, for both tracers and all three outputs, in the Cornell room, the stress hall and the scenes with a sky. Whole-frame GPU time is the same within 0.01 ms (0.99 / 0.99, 0.78 / 0.78, 4.49 / 4.49 and 1.93 / 1.94 ms for the four rows of the mode); the CPU's encoding takes 0.01–0.02 ms more. Scenes with a sky cost 0.2 ms more (the valley: 1.53 → 1.77 ms, 1.20 → 1.42 ms with Metal's tracer), for the Metal 3 command buffer in the middle of the frame described below. So Metal 4 buys this renderer nothing yet: its frames were already one compute encoder with few bindings.

What Metal 4 does differently on macOS 26.5, found while matching the images:

* `MTL4ComputeCommandEncoder.generateMipmaps` keeps one texel of each 2×2 instead of their mean, for 2D, array and 3D textures alike (a 0…1 ramp ends in a 1×1 level of 0.98, not 0.49). The sky's mips are its means, so skies came out hazier. So the per-frame mip chains (the sky's, the water's waves, slopes and caustics) are made by kernels in the frame's own encoder (`Shaders/Mips.metal`): each texel a bilinear sample of the level above at the center of its 2×2, which is what the blit encoder's `generateMipmaps` makes, bit for bit (`MipKernelTests`; the mean of four reads, rounded to the nearest half, differed in about 1% of texels near ties, and written as a float without that rounding in half of them). Only the clouds' 3D noise, made once, still goes through the Metal 3 queue. Whole frames under Metal 4 got 6 to 14% faster (the world's start 5.17 → 4.47 ms, its woods 4.86 → 4.23, its flight at 3x 6.98 → 6.37; the Forest 8.21 → 7.72 and 7.30 → 6.67 moving; the default look, which has no mips, the same). (The water mode renders the same frames on both APIs, bit for bit, and the same frames every run. Its settings after the first used to end in one of a few states, 1.3 to 7 levels RMS apart, which at first looked like a difference between the APIs. It was the runs themselves. A scene allocated where the last one had been freed had the same `ObjectIdentifier`, so the water kept the last scene's surfaces and looks; scenes now carry a `serial`, which the water and the sky's full bake compare instead. And whether a setting's water counted as the last setting's, so its map was kept instead of drawn again around the new camera, depended on the order `JSONEncoder` happened to write the bodies' keys in; the key now encodes them with sorted keys.)
* MetalFX's Metal 4 denoising scaler failed an assertion in MPSGraph as it was created (`Incompatible shape for parameter at index 0`) for nearly every size on macOS 26.5: of 19 tried, only 960×540 and 960×544 to twice that worked. There the denoiser stays the Metal 3 one under Metal 4. On macOS 27.0.1 every size tried is made, and with `METALRENDERER_MFX4=1` (macOS 27) a Metal 4 frame encodes the Metal 4 scaler into its own command buffer (`Metal4Frame.upscale`: it waits for the frame's work through a fence, and the next encoder's barrier waits for it). It is off by default: it does part of its work in Metal 3 command buffers of its own, beside the frame's and without the interlude's gate, and in the first frames of a big scene put in (the massive Destruction, after any scene switch) the frame's command buffer timed out after 4 s, and every frame's work failed from then on (5 of 5 runs; the Metal 3 scaler in the interlude, 0 of 4). That is what broke switching scenes in the app. Its frames are Metal 3's bit for bit (the default look, the showcase, the Forest at 3x) and about as fast: whole frames 2.50 → 2.45 ms in the default look, 4.50 → 4.46 in the showcase, 6.47 → 6.55 in the Forest at 3x. What it removes is the last Metal 3 command buffer of an upscaled frame, and with it the render thread's wait before committing one. (The frame interpolator stays a Metal 3 one in an interlude, no longer linked to the scaler there: in-between pictures 0.05–0.06 dB above the linked ones.) MetalFX's Metal 4 temporal and spatial scalers work and match.
* **Virtual geometry on ray-tracing hardware** (M4 Max, macOS 27, the `gallery` mode, October 2026). DirectX's clustered geometry and partitioned top-level structures have no counterpart in Metal: the macOS 27.0 SDK's headers have neither, so a change of cut still builds an instance's whole BLAS.
  * **Moving through the gallery** (`vg1 camera`, `METALRENDERER_VG_SYNC=0`, `METALRENDERER_BENCH_SPLIT=0`, whole frames, medians of 5 alternating rounds, the same sign in every round): 4.42 → 3.84 ms, p95 6.92 → 5.17 ms, CPU 0.84 → 0.51 ms, with about 720 → 260 BLAS builds over the path. Full-detail meshes take 3.65 ms there, so what is left of the builds is about 0.2 ms. Waiting on small changes is nearly all of that gain: compaction alone costs about 0.1 ms there (4.61 → 4.72 ms).
  * **Compaction** takes the cut's triangles and structures from 76 to 60 MB at the overview and 194 to 153 MB in the close-up (the triangles' 72 bytes each stay, so the structures shrink by a third, not the half an M1 Max's would suggest). It makes a build up to about 1.8 times as long, in the background (a close-up's cut 26–32 → 43–47 ms).
  * **Still frames cost the same** (2.00, 2.94 and 3.65 ms; trace 0.11, 0.87 and 0.14 ms, either way), and their images are identical to before. Along the moving path, 12 recorded frames (JPEGs, every other pixel) differ from a control by RMS 0.6–0.8 of 255 where two runs of the control differ by 0–0.6, with at most 0.03% of pixels over 16 levels. That was with the waiting alone, at 60 Hz; at a lower frame rate a cut waits longer in time. `Tools/eval/gallery.py` scores the stills the same before and after (27.87 dB at the overview, 27.17 and 28.52 dB in the close-up, flicker 0.43 and 0.47); it doesn't score the moving path.
  * **The clusters mode was far slower here too:** 18.1, 31.6 and 26.4 ms against the BLAS mode's 2.0, 2.9 and 3.7 (3 runs), with no software traversal to blame: every box a ray meets still went back to the shader, and cluster boxes overlap. So it was removed, with its GPU cut and page streaming (`VirtualGeometry.swift`, `VGStreamer.swift`); the cached pages keep each cluster's small tree, which nothing reads now, so that no cache had to be rebuilt.
  * **What didn't help:** `.minimizeMemory` on the cuts' builds saved no memory (76 MB) and made the close-up's trace 11% slower. `.preferFastBuild` gained 0.3 ms alone but only 0.05 ms once small changes wait, within noise, and its effect on tracing wasn't measured. Waiting longer (a fifth of the triangles, 32 passes) gained another 0.1 ms and was left out: the error on screen is what grows.
  * **Not built:** a BLAS per cluster group under an instance structure per model, the nearest thing to clustered geometry. It would add the third level of instancing that costs rays about twice as much on this hardware (see "Generated plants"). A partitioned top level by nesting would add it too, for a pass of 0.05–0.3 ms. BLASes per spatial chunk of a model, with no third level, could rebuild less, but only about 0.2 ms of builds is left to save.
* **What Metal 4 still costs** (macOS 27.0.1, M4 Max, whole frames, after the mips and the denoiser moved into the frame): the open world 3.74 against Metal 3's 3.37 ms at its start, 3.44 against 3.04 in its woods; the default look 2.46 against 2.19; the Forest at rest 7.15 against 6.79 (moving in the wind Metal 4 is 7% faster). Each pass alone is as fast or faster on Metal 4 (the world's add up to 3.78 ms against 4.46); overlapping the passes helps both alike (`METALRENDERER_OVERLAP=0` costs each 0.5 to 0.65 ms); barriers without the device-wide flush (`visibilityOptions` none) changed nothing. A Metal System Trace of the world's frames shows the rest: the water's near patch, refitted every frame through the Metal 3 queue, with the GPU idle about 0.19 ms before it and 0.07 after. It stays there: a Metal 4 refit of a structure Metal 3 built lost its triangles (the near patch missing from every frame), one of a structure Metal 4 had built came out stale after a change of scene, and building it from scratch in the frame instead cost 0.3 to 0.5 ms more than the interlude. What only rebuilds (a liquid's surfaces: `PrimitiveRefit` with nothing to refit) is built in the frame now, through Metal 4 descriptors made from Metal 3's: the same frames, moving liquids 3.3% faster (7.67 → 7.42 ms at 16k particles, 9.47 → 9.17 at 64k).
* Before macOS 27 the denoiser runs in a Metal 3 command buffer between two of the frame's Metal 4 ones (as the mips did, and as the frame interpolator does); each queue waits for the other through an `MTLSharedEvent`. The Metal 3 one is committed only once the Metal 4 work before it is done (the render thread waits on the event). Committed earlier, with only its own wait on the GPU holding it back, it now and then hung the GPU in one of the ray-tracing passes before it: 16 of 30 runs of 1,080 showcase frames, 1 of 60 this way, and the frames are the same bytes. It costs MetalFX's frames 0.06 ms of GPU time (2.47 → 2.53 ms in `quick`). With virtual geometry on, frames overlapping as in the app still hung in 4 runs in 60 until the BLASes its cuts retire left the residency set at once (`VirtualBLAS.takeReleased`, `FrameEncoder.release`) instead of at the sweep every 256 frames: 0 of 120 since. That also keeps camera moves from stalling: each switch back from MetalFX's Metal 3 command buffer takes longer the more the set holds (nothing below about 2,400 allocations, 60–90 ms past 3,000, the GPU idle), and a camera move's retired BLASes used to fill it with thousands. `.claude/notes/metal4-hang-handoff.md` has every run.
* Texture streaming: a residency set takes no sparse heap, so the streamed textures are placement sparse on a placement heap. The streamer hands out the heap's tiles and the queue maps them between the frame's command buffers. A placement-sparse texture is not part of its heap: each one is declared every frame, or the residency set lets it go 600 frames after its last upload and the kernels that sample it fault. The Gallery's and the city's benchmark frames match Metal 3's bit for bit.
* Argument-table bindings are captured at each dispatch, so one table serves the whole frame. `MTL4Compiler` takes the same MSL 3.2 source and function constants. Metal 4 requires indirect TLAS instance descriptors (72 bytes, the mesh's structure by resource ID).
* Not there under Metal 4: the settings panel's per-pass GPU timings (they time encoders, and a Metal 4 frame is one).

What didn't help:

* Building the TLAS for fast intersection instead of for a fast build (`METALRENDERER_TLAS_BUILD=fast`): the trace gets 0.04 ms slower in the stress hall with 2000 objects (0.76 → 0.80 ms, in each of three alternating rounds). A default-quality build (`default`) traces the same 0.76 ms. The refit most frames matters more than how the tree was built. (A scene in which nothing moves is another matter: its tree is built once, at default quality, and never refitted, and the open world's 727,000 instances trace 6% faster for it than with a tree built fast.)
* The per-mesh structures' fast-intersection build and compaction (`METALRENDERER_BLAS=default` turns them off) measure the same on the procedural scenes (0.76 ms either way), whose meshes are tiny (0.1 MB of structures). They change which of two coplanar triangles a few rays hit: stills differ by at most 3 levels. The glTF gallery is where they could show.

## Where to go next

1. **Many lights, sharper:** sampled lights scale flat but score below the picker removed in November 2026 up to 1024 lights, because the denoiser blurs noisy radiance where that picker's denoiser blurred only visibility. MegaLights closes part of the gap. ReSTIR DI, removed in November 2026, closed most of the flicker gap for about ten times the cost; it can be brought back from git history if a scene needs it.
2. **Metal's tracer, everywhere:**
   * Measure the M4 Max (hardware ray tracing, Metal 4's ray tracing): leaf cards have only been measured in software on the M1 Max.
   * The wind's refits under Metal 3: the variants the plants within the sway reach name, two to an encoder, are 2% of the moving forest's frame on the M1 Max at the default 20 m (a fifth before the reach). Fewer variants named (buckets shared by more plants), or refits spread over frames, would cut it more.
   * Leaf cards: every card triangle goes back to the shader for its alpha test (2.7 times as slow as the custom tracer's in software). Opaque card cores with only the edges alpha tested would hand back fewer.
   * With 2000 objects the frame still costs more than with 400; sorting secondary rays by direction for coherence is the thing to try.
3. **Better GI caching:** radiance cascades' multi-bounce feedback falls back to the scene's average indirect light at points no screen pixel covers, and cascades lose 7 dB to the path tracer in cluttered scenes like the stress hall. A coarse world-space irradiance volume (or DDGI probes) would give those points real local values.
5. **The crowd, further:**
   * Write the walkers' transforms on the GPU (instance data and Metal's instance descriptors), which is what the CPU still does per character and frame.
   * Metal's tracer pays per refitted structure: refit half the slots a frame, or build the poses' structures with Metal 4's own acceleration-structure encoder where it exists.
   * Pick a pose's level of detail by its nearest character's distance, with full-detail slots for the characters next to the camera.
   * Keep the bots' two materials (a material index per triangle), and read skins and animations from glTF too.
6. **Specular, better:** reflections reproject with surface motion, so glossy reflections smear a little in camera moves (virtual-point reprojection would fix that), and secondary hits treat specular as diffuse.
7. **Virtual geometry:** the cut on the GPU, feeding Metal's BLAS builds, would let the cut update every frame; LOD cross-fades would hide the rare pop.
8. **Texture compression:** ASTC or BC7 would cut the texture cache (2.5 GB) and streaming bandwidth by 4×.
