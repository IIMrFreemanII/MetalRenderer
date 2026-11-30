// ---------------------------------------------------------------------------------------------
// Shared types — layouts must match GPUTypes.swift exactly.
// ---------------------------------------------------------------------------------------------

struct Uniforms {
    float4 camPos;          // xyz
    float4 camRight;        // xyz, w = tan(fovX/2)
    float4 camUp;           // xyz, w = tan(fovY/2)
    float4 camForward;      // xyz, w unused
    float4 prevCamPos;
    float4 prevCamRight;
    float4 prevCamUp;
    float4 prevCamForward;
    float4 skyColor;
    uint width;
    uint height;
    uint frameIndex;
    uint lightCount;
    uint bounces;
    uint flags;
    uint viewMode;
    uint instanceCount;
    float4 jitter;          // xy = this frame's sub-pixel jitter, zw = previous frame's (pixels)
    float4 denoise;         // x = luminance sigma, y = max history frames, z = anti-lag strength (0 = off), w = variance scale
    uint4 lightGroupEnd;    // w = the analytic lights (the mesh lights follow them); xyz = w
    uint4 lightTable;       // x = light-table entries (after the lights in their buffer), y = suns, z / w = sun lights
    float4 post;            // x = exposure (linear scale), y = tone curve: 0 ACES, 1 AgX, 2 Reinhard, 3 none, 4 film,
                            // z = flags: 1 the grade below, 2 auto exposure's meter (PostSettings), w = film's white clip
    float4 grade;           // the colour grade: red and blue gains (white balance), saturation, contrast
    float4 film;            // the film curve: slope, toe, shoulder, black clip
    float4 interiorLo;      // xyz: the walkable interiors' box (Scene.interiorBox; empty: lo > hi), where GI's hits see
    float4 interiorHi;      //   the sun through a shadow ray (giSunVisibility), its light map too coarse for rooms
    float4 backdrop;        // xyz: what camera rays that hit nothing see in place of the sky, w = 1 when on (Scene.backdrop)
};

struct MeshData {
    uint firstIndex;
    uint indexCount;
    uint vertexOffset;  // a skinned character's pose slot: its vertices are this far after the ones its indices name
    uint prevOffset;    // ...and its previous frame's positions this far after those (0 = the mesh doesn't deform)
    uint sways;         // 1 = ground cover that leans in the wind (FOLIAGE: coverLean in Shaders/Foliage.metal)
    uint cutout;        // leaf cards (ALPHA_TEST): see GPUMesh
    // STREAMED: a mesh in a buffer of its own (MeshBlock in SceneBuffers.swift) instead of the scene's, or null. There:
    // `vertexCount` positions, as many normals, as many UVs, `indexCount` indices into them, a material offset
    // (a byte) per triangle.
    device const float3* block;
    uint vertexCount;
    uint lod;           // level of detail + 1, 0 = none (GPUMesh.lod): the geometry debug views' LOD level
    // TERRAIN: a terrain's sector: 1 + its layer table's first record in SceneShading.procParams (Shaders/Terrain.metal);
    // its block has a layer weight per vertex (16 bytes) after its triangles' materials. 0: not a terrain's.
    uint terrain;
    uint pad;
};
static_assert(sizeof(MeshData) == 48, "MeshData: GPUMesh");

struct InstanceData {
    float4x4 transform;
    float4x4 prevTransform;
    float4x4 normalMatrix;
    uint meshIndex;
    uint materialIndex;
    uint pad0;
    uint pad1;
};

struct Material {
    float4 albedo;      // rgb = base colour, a = metallic
    float4 emission;    // rgb = emitted radiance, a = roughness
    float4 params;      // x = specular weight (0 = diffuse only, the generated scenes), y = normal scale,
                        // z = 1: its emission is sampled as an emissive-mesh light,
                        // w = translucency (leaves): this share of them is lit from behind (traceSurface);
                        //     < 0: skin, -w its strength (0...1), + 2 where it is thin (Hair.metal skinUnshadowed)
    uint4  textures;    // base colour, metallic-roughness (G = roughness, B = metallic), normal, emissive; ~0 = none
};

// A procedural material's extras (GPUTypes.swift GPUMaterialExtra; MATERIAL_EXTRAS: one per material, defaults for
// the others): its height (parallax) and opacity textures, and how it is sampled.
struct MaterialExtra {
    uint4  textures;    // x = height, y = opacity; ~0 = none; z = 1: procedural (a mesh without UVs gets planar ones);
                        // w = its program (PROCEDURAL_CODE: computed in the shading, MatShaderCode), ~0: baked;
                        // z = 2: a scan's, 3 (GRID_KIND): a grid floor, its surface previewGrid's (Surface.metal)
    float4 surface;     // x = parallax depth (UV units), y = UV scale, z = opacity cutoff, w = AO strength (the
                        //   metallic-roughness texture's R darkens the base colour by it; 0: R isn't occlusion)
    float4 sheen;       // MATERIAL_LOBES: rgb = a cloth's sheen colour (0 = none), a = its roughness
    float4 anisotropy;  // MATERIAL_LOBES: x = how much the highlight stretches along the tangent (0...1), y = the
                        //   tangent's turn from the UVs' U (radians)
};

// Bindless material textures (Renderer: an array of MTLResourceIDs).
struct MaterialTexture {
    texture2d<float> t;
};

struct EmissiveTriangle;
struct RegirParams;
struct RegirReservoir;

// The sky (GPUTypes.swift GPUSkyParams); see "Sky and clouds" below.
struct SkyParams {
    float4 sun;          // xyz = toward the sun (unit), w = its angular radius. (The open world's night: the moon.)
    float4 sunTop;       // rgb = sun irradiance above the atmosphere (atmosphere mode)
    float4 sunGround;    // rgb = sun irradiance at the ground (the sun light's colour)
    float4 glow;         // xyz = toward what else lights the atmosphere: the sun under the horizon, once the moon is
    float4 glowTop;      //   the light; rgb = its irradiance above the atmosphere (0 = nothing else)
                         //   glow.w = how bright the stars are (0 = none: by day)
    float4 cloudLayer;   // x = cloud base altitude (m), y = top (m), z = coverage (0...1), w = extinction (1/m)
    float4 cloudShape;   // x = shape noise tile (m), y = detail erosion, z = time (s), w = shadow strength
    float4 wind;         // xyz = wind (m/s), w = weight of a new cloud sample in a texel (1 = replace)
    float4 shadowMap;    // xy = centre (x, z) of the cloud-shadow square, z = its half size (m), w = ground height
    float4 ground;       // rgb = ground albedo below the horizon, w = the sky's observer altitude (m)
    uint4  flags;        // x = SKY_ATMOSPHERE / SKY_IMAGE, y = SKY_CLOUDS | SKY_SHADOWS | ..., z = update phase 0...15,
                         //   w = frame (jitters the cloud march)
    float4 place;        // the clouds are the world's, not the scene's: xy = where the scene's origin is in the world
                         //   (x, z; the open world's), zw = where the sky's observer is in the scene (x, z)
};

constant uint SKY_ATMOSPHERE = 1, SKY_IMAGE = 2;
constant uint SKY_CLOUDS = 1, SKY_SHADOWS = 2, SKY_UPDATE_ALL = 4, SKY_CLOUDS_OVER_IMAGE = 8;

// Buffer 7 of every kernel that shades ray hits: materials, per-vertex UVs and the texture table; the sky.
struct WaterScene; // Shaders/WaterCommon.metal

struct SceneShading {
    device const Material*        materials;
    device const float2*          uvs;
    device const MaterialTexture* textures;
    device const float*           minLod;      // per texture: finest resident mip level (texture streaming)
    device atomic_uint*           feedback;    // per texture: 16 counters, samples wanting each mip level this frame
    device const EmissiveTriangle* emissive;   // emissive-mesh lights' triangles
    device const uchar*           triangleMaterials;   // with MULTI_MATERIAL: per triangle of the index buffer, what to
                                               // add to its instance's material index (a mesh of several materials)
    texture2d_array<float>        sky;         // with FLAG_SKY_MAP: [0] upper, [1] lower hemisphere (skyKernel)
    texture2d<float>              cloudShadow; // with SKY_SHADOWS: transmittance toward the sun (cloudShadowKernel)
    SkyParams                     skyParams;
    device const MaterialExtra*   extras;      // with MATERIAL_EXTRAS: per material (procedural materials' extras)
    device const float4*          procParams;  // with PROCEDURAL_CODE: the programs' parameters (MatShaderCode)
    device const WaterScene*      water;       // with WATER: this frame's water (Renderer+Water.swift)
    device const uchar4*          damage;      // with cars: per vertex, its car's crush, scrape, dirt, dark lamp (SceneBuffers.damage),
                                               // or null
};
static_assert(sizeof(SceneShading) == 304 && __builtin_offsetof(SceneShading, extras) == 272 && __builtin_offsetof(SceneShading, procParams) == 280
              && __builtin_offsetof(SceneShading, water) == 288 && __builtin_offsetof(SceneShading, damage) == 296,
              "SceneShading: Renderer writes these offsets (shadingSkyOffset, shadingParamsOffset, shadingExtrasOffset, shadingWaterOffset, "
              "shadingDamageOffset)");

constant uint NO_TEXTURE = 0xFFFFFFFFu;

// One light (GPUTypes.swift GPULight). Analytic lights come first (u.lightGroupEnd.w of them); emissive-mesh lights
// follow, up to u.lightCount.
struct Light {
    float4 positionRadius;  // xyz = centre (unused by the sun), w = radius (sphere, spot, tube; mesh: bounding sphere),
                            //   angular radius in radians (sun)
    float4 color;           // rgb = intensity (sphere, spot, tube), irradiance (sun), radiance (rect),
                            //   sum of radiance x area (mesh); w = 4 x type (LIGHT_*; the low 2 bits are 0), so
                            //   the per-light weight loops read only the first 32 bytes of a sphere light
    float4 axis;            // xyz = spot axis, rect normal (it emits along it), direction toward the sun,
                            //   tube half axis (centre +- axis), mesh mean normal; w = mesh: its material, from
                            //   its instance's first (a mesh of several materials)
    float4 params;          // spot: cos outer, cos inner | rect: half-width tangent xyz, half height
                            // sun: light-map bounds centre xyz, radius | mesh: first triangle, triangle count,
                            //   flatness, instance (uints bit cast, but flatness)
};

constant uint LIGHT_SPHERE = 0;
constant uint LIGHT_SPOT   = 1;
constant uint LIGHT_SUN    = 2;
constant uint LIGHT_RECT   = 3;
constant uint LIGHT_TUBE   = 4;
constant uint LIGHT_MESH   = 5;

// One bit per LIGHT_* type the scene has (function constant 0). The renderer specialises the pipelines per scene,
// so the per-light loops of a scene with only sphere lights compile to exactly the sphere code; without the constant
// (e.g. a pipeline made without it) every type is handled. Bit 31 = LIGHT_TABLE: a scene with many lights (more than
// Scene.lightTableThreshold), where nothing may loop over the lights or keep something per light: GI and the path
// tracer sample the light table instead of per-light light maps, and the sky draws only the suns' discs.
// The bits above the types compile whole features in (below): a scene without them traces the code it always did.
constant uint lightTypesConstant [[function_constant(0)]];
constant uint LIGHT_SPEC = is_function_constant_defined(lightTypesConstant) ? lightTypesConstant : 0x7F00003Fu;
constant uint LIGHT_TYPES = LIGHT_SPEC & 0x3Fu;
constant bool LIGHT_TABLE = (LIGHT_SPEC & 0x80000000u) != 0;
// Bit 30 = FOLIAGE: the scene has assemblies (generated plants as shared parts, each part an instance of its own that
// the wind turns) or ground cover that leans. Without it the queries and the shading compile to what they were
// before assemblies.
constant bool FOLIAGE = (LIGHT_SPEC & 0x40000000u) != 0;
// Bit 19 = RIGID_ASSEMBLIES: some assemblies are buildings of window modules (Scene.Assembly.rigid). ASSEMBLIES: the
// queries walk three levels and a hit names its part (FOLIAGE's plants or these); the wind, the leaves and the voxels
// stay FOLIAGE's, so a city of modules doesn't trace the plants' code.
constant bool RIGID_ASSEMBLIES = (LIGHT_SPEC & 0x00080000u) != 0;
// Bit 18 = LIQUID: some instances are a liquid's surface (MASK_LIQUID), which camera rays are bent through (liquidKernel).
constant bool LIQUID = (LIGHT_SPEC & 0x00040000u) != 0;
// Bit 17 = SKIN: some materials are skin (Material.params.w < 0), lit wrapped and through thin parts (Hair.metal
// skinUnshadowed); without it the lights' code is what it was before skin (0.3 ms of the crowd's trace on an M1 Max).
constant bool SKIN = (LIGHT_SPEC & 0x00020000u) != 0;
// Bit 16 = PARTICLES: the scene has particle effects (ParticleTrace.metal), whose own structure the camera's layer,
// shadow rays, reflections and the path tracer look through.
constant bool PARTICLES = (LIGHT_SPEC & 0x00010000u) != 0;
constant bool ASSEMBLIES = FOLIAGE || RIGID_ASSEMBLIES;
// Bit 15 = MATERIAL_EXTRAS: some materials are procedural (Material Designer graphs, Scene+Procedural.swift): the
// shading reads their extras (SceneShading.extras): a UV scale, parallax from a height, occlusion.
constant bool MATERIAL_EXTRAS = (LIGHT_SPEC & 0x00008000u) != 0;
// Bit 21 = MATERIAL_LOBES: some of their extras have a sheen or anisotropy (always with MATERIAL_EXTRAS): the G-buffer
// carries them to the reflections and the composite.
constant bool MATERIAL_LOBES = (LIGHT_SPEC & 0x00200000u) != 0;
// Bit 14 = OPACITY: some of their instances cut holes by an opacity texture (TraceScene.opacity), which the queries
// alpha-test (OpacityLevels, Intersect.metal); always with ALPHA_TEST (its query loop).
constant bool OPACITY = (LIGHT_SPEC & 0x00004000u) != 0;
// Bit 13 = PROCEDURAL_CODE: some of them are code the shading runs (proceduralMaterial, Procedural.metal) rather than
// baked textures.
constant bool PROCEDURAL_CODE = (LIGHT_SPEC & 0x00002000u) != 0;
// Bit 12 = TERRAIN: the scene's ground is a terrain (Scene+Terrain.swift): its sectors' vertices carry 16 layer
// weights, and the shading blends the layers over their own material (terrainLayers, Surface.metal).
constant bool TERRAIN = (LIGHT_SPEC & 0x00001000u) != 0;
// Bit 11 = WATER: the scene has water (Scene+Water.swift): waterKernel bends the camera's rays into it through its
// own structures (Shaders/Water.metal), the composite puts its caustics on the sun's light under it.
constant bool WATER = (LIGHT_SPEC & 0x00000800u) != 0;
// Bit 10 = LEAF_TRANSMIT: the realistic look's leaves (SceneSettings.realism) are two-sided where the camera sees them:
// each takes the light on its near side and, tinted, what comes through it from the far side (Hair.metal
// leafUnshadowed), with its shadow rays from the side the light is on; elsewhere (GI's hits) a share of them is lit
// from behind as always (Surface.backlit).
constant bool LEAF_TRANSMIT = (LIGHT_SPEC & 0x00000400u) != 0;
// Bit 29 = ALPHA_TEST: the scene has leaf cards, triangles the ray queries cut out by an alpha mask (rtCutout).
constant bool ALPHA_TEST = (LIGHT_SPEC & 0x20000000u) != 0;
// Bit 28 = DEFORMING_MESHES: the scene has meshes whose vertices are rewritten every frame (a crowd's pose slots).
// Only then does a hit read MeshData's offsets and a previous position (the offsets cost the trace 7% in the stress
// hall when every scene paid for them).
constant bool DEFORMING_MESHES = (LIGHT_SPEC & 0x10000000u) != 0;
// Bit 27 = GLASS: some instances are window glass (MASK_GLASS), which camera rays pass through (glassKernel).
constant bool GLASS = (LIGHT_SPEC & 0x08000000u) != 0;
// Bit 26 = MULTI_MATERIAL: some meshes have several materials (SceneShading.triangleMaterials; the city's buildings).
constant bool MULTI_MATERIAL = (LIGHT_SPEC & 0x04000000u) != 0;
// Bit 25 = STREAMED: some meshes are in buffers of their own (MeshData.block; an open world's tiles), which a hit
// reaches through the mesh table.
constant bool STREAMED = (LIGHT_SPEC & 0x02000000u) != 0;
// Bit 24 = GROUPED: some instances are in blocks of their own (InstanceBlock in SceneBuffers.swift; the plants of an
// open world's tiles), which the scenes that have them share.
// TILED: each block's records are in a buffer of the block's. An instance's id is then its block's
// number and its place in the block (the scene's own instances are block 0), the same in every scene; a hit names
// its instance by it, and what is bound as the instances' records is a table of the blocks' addresses.
constant bool GROUPED = (LIGHT_SPEC & 0x01000000u) != 0;
constant bool TILED = GROUPED;
// Bit 23 = VOXEL_BOXES: far plants are voxel boxes (VoxelLOD.swift): bounding boxes whose rays the ray queries march
// through the plant's grid (rtVoxels).
constant bool VOXEL_BOXES = (LIGHT_SPEC & 0x00800000u) != 0;
constant bool VOXELS = VOXEL_BOXES;
// Bit 22 = SDF_SHAPES: some instances are SDF shapes (Shaders/SDF.metal), which the ray queries sphere-trace in
// their intersection queries' loop (their boxes).
constant bool SDF_SHAPES = (LIGHT_SPEC & 0x00400000u) != 0;
// Bit 20 = HAIR_CURVES: some meshes are strands, round Catmull-Rom curves (Scene.addCurves) that the ray queries meet
// (MSL 3.1 and later; before that none are drawn).
#if __METAL_VERSION__ < 310
constant bool HAIR_CURVES = false;
#else
#define HAS_CURVES 1
constant bool HAIR_CURVES = (LIGHT_SPEC & 0x00100000u) != 0;
#endif
constant uint INSTANCE_BLOCK_SHIFT = 20, INSTANCE_IN_BLOCK = (1u << INSTANCE_BLOCK_SHIFT) - 1u;
struct InstanceBlockRef { device const InstanceData* records; };
inline InstanceData instanceRecord(device const InstanceData* instances, uint id) {
    if (TILED) {
        instances = ((device const InstanceBlockRef*)instances)[id >> INSTANCE_BLOCK_SHIFT].records;
        id &= INSTANCE_IN_BLOCK;
    }
    return instances[id];
}
constant bool POINT_LIGHTS_ONLY = (LIGHT_TYPES & ~3u) == 0;   // spheres and spots

// One triangle of an emissive-mesh light (GPUTypes.swift GPUEmissiveTriangle), object space.
struct EmissiveTriangle {
    float4 v0;    // xyz = vertex 0, w = cumulative selection probability within its light (last = 1)
    float4 e1;    // xyz = v1 - v0, w = uv0.x
    float4 e2;    // xyz = v2 - v0, w = uv0.y
    float4 uv12;  // uv1, uv2
};

// Volumetric fog (GPUTypes.swift GPUFogParams / GPUFogVolume); see "Volumetric fog" below.
struct FogVolume {
    float4 centerShape;     // xyz = centre, w = shape (0 = box, 1 = sphere)
    float4 extentDensity;   // xyz = half extents (sphere: x = radius), w = extinction at the bottom (1/m)
    float4 albedoEdge;      // rgb = single-scattering albedo, w = edge softness (m)
    float4 params;          // x = noise amount, y = height falloff inside (1/m, from the bottom)
};

// The lens and the finish (Post.metal, Swift: GPUPostParams), passed with setBytes to their kernels.
struct PostParams {
    float4 bloom;           // x = strength (0 = none), y = threshold, z = exposure (linear scale), w = levels
    float4 lens;            // x = aperture: blur radius far behind the focus (output pixels), y = focus distance (m, 0 =
                            //   autofocus), z = largest blur radius (output pixels), w = autofocus easing per frame
    float4 finish;          // x = vignette, y = grain, z = chromatic aberration (share of the width at the corners)
    uint4  size;            // xy = output size, zw = traced size (normalDepth's)
    uint4  frame;           // x = frame index (the grain), y = bloom level being made (bloomDown / bloomUp)
    float4 motion;          // the motion blur: x = its length per frame's motion (0 = none), y = the longest (output pixels),
                            // w = 1: its texture holds previous positions (RenderTargets.motion), 0: motions (pixelMotion)
};
static_assert(sizeof(PostParams) == 96, "PostParams: GPUPostParams");

constant uint FOG_MAX_VOLUMES = 8;

// Whether p is inside the walkable interiors' box (lo > hi: there is none).
inline bool inInteriorBox(float4 lo, float4 hi, float3 p) { return all(p >= lo.xyz) && all(p <= hi.xyz); }

struct FogParams {
    float4 medium;          // x = height-fog extinction at the base (1/m), y = height falloff (1/m), z = base height
                            //   (constant density below), w = anisotropy g
    float4 albedo;          // rgb = height fog's albedo, w = ambient (sky colour x w lights the fog evenly)
    float4 noise;           // x = height fog's noise amount, y = noise tile size (m), z = time (s), w = this frame's
                            //   weight in the froxel history
    float4 wind;            // xyz = wind (m/s), w = haze: the share of the height fog's density that goes on beyond
                            //   the froxel grid, to the surface or without end (0 = none; fogHaze)
    float4 grid;            // x = near, y = far (view depth), z = log(far / near), w = depth slices
    uint4  counts;          // x, y = froxel columns and rows, z = volume count, w = FOG_* flags
    float4 interiorLo;      // xyz: the walkable interiors' box (Uniforms.interiorLo / Hi), where the sky's ambient light
    float4 interiorHi;      //   in the fog is occluded (fogSkyAmbient)
    FogVolume volumes[FOG_MAX_VOLUMES];
};

constant uint FOG_HISTORY_VALID = 1;   // last frame's froxel grid can be reprojected
constant uint FOG_REFLECTIONS   = 2;   // reflection rays are fogged too
constant uint FOG_ENABLED       = 4;
constant uint FOG_SKY_LIGHT     = 8;   // only the suns' light scatters in it (and the sky's), not the scene's other lights

constant uint FLAG_HISTORY_VALID = 1;
constant uint FLAG_DENOISE       = 2;
constant uint FLAG_UPSCALE       = 4;   // MetalFX on: write depth + motion for it, composite outputs linear color
constant uint FLAG_BLUE_NOISE    = 8;   // sample with the blue-noise texture instead of the hash RNG
constant uint FLAG_SEPARATE      = 16;  // direct and indirect light were denoised separately
constant uint FLAG_NO_CLAMP      = 32;  // no firefly clamp (reference images)
constant uint FLAG_LIGHT_MAPS    = 64;  // path tracer: bounce lighting from light-visibility maps
constant uint FLAG_SUN_VISIBILITY = 128;  // MegaLights wrote the suns' raw visibility (for MetalFX's diffuse guide, sunShadowGuide)
constant uint FLAG_ALL_LIGHTS    = 256; // accumulated references: one shadow ray per light (traceKernel, meshLightsKernel)
constant uint FLAG_LIGHT_DEBUG   = 2048; // view modes 19-20 (VIEW_LIGHT_TILES, VIEW_PICKED_LIGHT): Sampled or MegaLights writes what
                                         // the view shows into the debug texture (LightDebug.metal)
constant uint FLAG_SPECULAR      = 512; // specular materials present: material G-buffer, reflection pass, specular composite
constant uint FLAG_REFERENCE     = 1024; // accumulated reference: reflections follow full paths
constant uint FLAG_FOG           = 4096; // the composite applies the volumetric fog
constant uint FLAG_FOG_REFERENCE = 8192; // ...from the per-pixel reference march instead of the froxel grid
constant uint FLAG_SKY_MAP       = 16384; // the sky comes from the sky texture (atmosphere or image), not skyColor
constant uint FLAG_SAMPLED_LIGHTS = 32768; // direct light from a pass of its own (sampledLightsKernel)
constant uint FLAG_HDR_OUTPUT    = 65536; // MetalFX's denoising scaler follows: the composite writes the raw light and its guides
constant uint FLAG_WIND          = 131072; // FOLIAGE scenes: the wind is blowing (TraceScene.wind.z > 0), the plants' parts turn
constant uint FLAG_GI_DEBUG      = 262144; // the GI method wrote the "GI debug" view this frame (else it is black)
constant uint FLAG_POST          = 524288; // the lens effects follow (Post.metal): the composite writes the light as it is
constant uint FLAG_CONTACT_AO    = 1048576; // the composite takes contactAOKernel's shade off the indirect light
constant uint FLAG_AERIAL        = 2097152; // the composite puts the atmosphere's air in front of what it sees (aerialKernel)
constant uint FLAG_REFLECT_SKY   = 4194304; // a reflection's hit off screen asks a ray what of the sky it sees
constant uint FLAG_TINTED_SHADOWS = 16777216; // light through glass on its way to a surface takes its colour (glassShadowTint)
constant uint FLAG_DEEP_SHADOW_GUIDE = 33554432; // MetalFX's diffuse guide takes the sun's shadow deep (SUN_GUIDE_SHADE), for its metered exposure
constant uint FLAG_ENERGY        = 8388608; // specular keeps its energy and takes it from the diffuse (specularMultiscatter)
constant uint FLAG_PARTICLES     = 67108864; // the composite puts the particles' layer over the scene (particleLayerKernel)
constant uint FLAG_CASCADE_EMITTERS = 134217728; // radiance cascades light emissive meshes within their reach (cascadeEmitterReach):
                                                 // their rays see the emission there, direct light samples only beyond it
// The light debug views (RenderSettings.viewModes; LightDebug.metal), drawn from the geometry debug texture.
constant uint VIEW_LIGHT_TILES = 19, VIEW_PICKED_LIGHT = 20, VIEW_LIGHT_BOUNDS = 21;
// Compiled-in flags. A configuration fixes most of these bits for every frame, so the renderer makes variants of the
// big kernels with them as function constants (Pipelines.swift, KernelVariants): what a variant doesn't do is not in
// its code and holds no registers. Constants 1 and 2 are bits of Uniforms.flags and which of them are compiled in;
// 3 and 4 the same for the kernel's own flags (TRACE_*, REFLECT_FOG). A bit outside the mask, and
// every bit of a pipeline made without the constants, is read from the uniform as before.
constant uint fixedFlagsConstant    [[function_constant(1)]];
constant uint fixedFlagMaskConstant [[function_constant(2)]];
constant uint fixedPassConstant     [[function_constant(3)]];
constant uint fixedPassMaskConstant [[function_constant(4)]];
constant uint FIXED_FLAG_MASK = is_function_constant_defined(fixedFlagMaskConstant) ? fixedFlagMaskConstant : 0u;
constant uint FIXED_FLAGS     = is_function_constant_defined(fixedFlagsConstant) ? fixedFlagsConstant : 0u;
constant uint FIXED_PASS_MASK = is_function_constant_defined(fixedPassMaskConstant) ? fixedPassMaskConstant : 0u;
constant uint FIXED_PASS      = is_function_constant_defined(fixedPassConstant) ? fixedPassConstant : 0u;
// `bit` of Uniforms.flags (flagOn) or of the kernel's own flags (passOn): the compiled-in value where there is one.
inline bool flagOn(uint flags, uint bit) { return (((FIXED_FLAG_MASK & bit) != 0 ? FIXED_FLAGS : flags) & bit) != 0; }
inline bool passOn(uint flags, uint bit) { return (((FIXED_PASS_MASK & bit) != 0 ? FIXED_PASS : flags) & bit) != 0; }
// The wind, for the ray queries and the shading, which see no uniforms: compiled in or out where the kernel's variant
// fixes FLAG_WIND, else `blowing` (the scene's wind strength, read at run time).
inline bool windOn(bool blowing) { return (FIXED_FLAG_MASK & FLAG_WIND) != 0 ? (FIXED_FLAGS & FLAG_WIND) != 0 : blowing; }
constant uint CACHED_LIGHT_SAMPLES = 4; // lightIllumCached: light-map lookups per hit with more than 8 lights

constant uint MASK_GEOMETRY = 1;     // see Scene.maskGeometry
constant uint MASK_LIGHTS   = 2;     // the lights' visible shapes and the camera-only motes (Scene.maskLights)
constant uint MASK_GLASS    = 4;     // window glass: met by camera rays only (MASK_ALL), so light passes through it
constant uint MASK_VOXELS   = 8;     // VOXEL_BOXES: a far plant's box, met by the rays that meet MASK_GEOMETRY (voxelMask)
constant uint MASK_LIQUID   = 32;    // a liquid's surface (Scene.maskLiquid): only liquidKernel's rays meet it
constant uint MASK_ALL      = 0xFF;
// What a ray is for, in bits 8-11 of the mask it is traced with (rayMask): the traversal counters are kept per class
// (RT_STATS, TraversalStats). Instances' masks never have these bits; the ray queries take them off.
constant uint RAY_CLASS_SHIFT = 8;
constant uint RAY_CAMERA = 0, RAY_SHADOW = 1, RAY_GI = 2, RAY_SPECULAR = 3, RAY_FAR = 4, RAY_LIGHTMAP = 5;
constant uint RAY_CLASSES = 6;   // TraversalStats.classes
inline uint rayMask(uint mask, uint cls) { return mask | (cls << RAY_CLASS_SHIFT); }
inline uint rayClass(uint mask) { return (mask >> RAY_CLASS_SHIFT) & 0xFu; }
// A ray cone's spread, radians per unit distance (no curvature), for GI rays: a coarse fixed one, since their hits get
// integrated anyway. Texture filtering (traceSurface) uses it.
// The neural pile's step on the GPU (NeuralStep.metal, NeuralGPUStepper): GPUNeuralParams, GPUNeuralBody.
struct NeuralParams {
    uint4  counts;   // x bodies, w the world's substeps (the grab's pulls)
    float4 step;     // x the step's length (s), y 1 / PhysicsWorld.maxContacts
};
static_assert(sizeof(NeuralParams) == 32, "NeuralParams: GPUNeuralParams");

struct NeuralOp {      // one pass of the network (GPUNeuralOp)
    uint4  dims;      // rows (with NEURAL_ROWS_FROM: the index of the count in the rows buffer), in, out, flags
    uint4  at;        // x's row stride, y's row stride, the weight's (or gain's) offset, the bias's (floats)
    float4 more;      // x the LayerNorm's epsilon
    uint4  at2;       // the fused blocks' further offsets: b2, the norm's gain and bias, W_sr (floats)
};
static_assert(sizeof(NeuralOp) == 64, "NeuralOp: GPUNeuralOp");

struct NeuralBody {   // a body's BodyConstants, as the features read them
    float4 kind;      // xyz box, sphere, cylinder (one-hot); w its bounding radius
    float4 extents;   // xyz its half extents; w log mass
    float4 moments;   // xyz log principal moments; w friction
    float4 more;      // x restitution, y spin radius (FeatureBuilder.spinRadius)
};
static_assert(sizeof(NeuralBody) == 64, "NeuralBody: GPUNeuralBody");

constant float GI_RAY_SPREAD = 0.05f;

constant float RAY_EPSILON  = 1e-3f;
constant float FIREFLY_CLAMP = 10.0f;
constant float NEAR_PLANE   = 0.05f; // only used to encode the reversed-Z depth MetalFX reads
