// MetalRenderer shaders: ray traced direct light + path traced global illumination + SVGF-style denoiser.
// Compiled at runtime (Pipelines.compile) — press R in the app to hot-reload after editing. This file is the entry:
// the code lives in Shaders/, spliced in below by ShaderSource.swift (the runtime compiler has no include path).

#include <metal_stdlib>
using namespace metal;

#include <metal_raytracing>
using namespace metal::raytracing;

// In this order: a piece may use what the pieces above it declare.
#include "Shaders/Types.metal"             // structs shared with GPUTypes.swift, flags, flagOn / passOn
#include "Shaders/Sampling.metal"          // hashes, Rng, Sampler (blue noise), hemisphere sampling
#include "Shaders/Foliage.metal"           // generated plants: the wind that turns their parts
#include "Shaders/SDF.metal"               // SDF shapes: their distance fields and the march through them
#include "Shaders/Intersect.metal"         // Ray, Hit, TraceScene and the ray queries (Metal's intersector)
#include "Shaders/ParticleTrace.metal"     // particles as rays meet them: billboards, flipbooks, their transmittance
#include "Shaders/Procedural.metal"        // procedural materials as code (the Material Designer's shader-code mode)
#include "Shaders/Surface.metal"           // SceneData, sky lookups, the specular BRDF, materials, traceSurface
#include "Shaders/WaterCommon.metal"       // water: its looks, its map, waves, ripples and foam, the sun under it
#include "Shaders/Lights.metal"            // every light type's evaluation, shadow targets, picks, the light table
#include "Shaders/Hair.metal"              // strands: the hair BSDF (Chiang et al. 2016) and its lights
#include "Shaders/Regir.metal"             // the light grid (ReGIR) and regirBuildKernel
#include "Shaders/LightSampling.metal"     // light samples and RIS, octahedral mapping, light-visibility maps, view directions
#include "Shaders/LightTree.metal"         // the path tracer's many lights: a bounding hierarchy, drawn by importance
#include "Shaders/Fog.metal"               // volumetric fog: fogInject / fogIntegrate / fogReference
#include "Shaders/Sky.metal"               // atmosphere, clouds, the sky map and its noise
#include "Shaders/Mips.metal"              // mip chains under Metal 4: 2x2 means (Metal4Frame.generateMipmaps)
#include "Shaders/Trace.metal"             // traceKernel, the references' mesh lights
#include "Shaders/Glass.metal"             // glassKernel: window panes over the traced G-buffer
#include "Shaders/Liquid.metal"            // liquidKernel: camera rays bent through liquids, liquidApplyKernel
#include "Shaders/Water.metal"             // waterKernel: camera rays bent into water, its surface, waterApplyKernel
#include "Shaders/SampledLights.metal"     // direct light from sampled lights (above Scene.lightTableThreshold)
#include "Shaders/MegaLights.metal"        // MegaLights: tile light lists and the light tree, a few shadow rays a pixel
#include "Shaders/LightDebug.metal"        // the light bounds view: each light's shape and reach as lines
#include "Shaders/Reflections.metal"       // reflectionKernel (specular materials)
#include "Shaders/PathTrace.metal"         // pathTraceKernel: the reference path tracer (Reference "Path traced")
#include "Shaders/Denoise.metal"           // SVGF temporal, a-trous
#include "Shaders/Output.metal"            // geometry debug views, composite, tone map, accumulate
#include "Shaders/Post.metal"              // the lens and the finish: depth of field, bloom, vignette, grain
#include "Shaders/WorldCache.metal"        // irradiance probes in world space for the cascades' hidden hits
#include "Shaders/RadianceCascades.metal"  // the radiance cascades GI mode
#include "Shaders/Crowd.metal"             // skinned characters: pose slots' matrices and vertices (crowd* kernels)
#include "Shaders/Physics.metal"           // rigid bodies: broad and narrow phase, the XPBD substeps, poses (physics* kernels)
#include "Shaders/PhysicsCars.metal"       // node-beam cars: a threadgroup a car, its substeps in one dispatch (physicsCar* kernels)
#include "Shaders/NeuralStep.metal"       // the neural pile's step on the GPU: its graph (neural* kernels, NeuralGPUStepper)
#include "Shaders/Fluid.metal"             // liquids: PBF and MLS-MPM, their pour and their pushes on bodies (fluid* kernels)
#include "Shaders/FluidSurface.metal"      // liquids' surfaces: splat, blur, surface nets into the scene's buffers
#include "Shaders/ParticleSim.metal"       // particle effects: a step's begin, emit and simulate, the pose (particle* kernels)
#include "Shaders/ParticleLight.metal"     // ...their light, the camera's layer of them, the heat haze
#include "Shaders/Gizmo.metal"             // the VFX editor's gizmos: lines over the finished frame
#include "Shaders/Pick.metal"              // the Material Designer's click-to-pick: the material under a click
