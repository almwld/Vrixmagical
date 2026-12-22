# VRIX object scanning — current integration boundary

## Implemented in the Flutter app

- The scanner uses the existing `flutter_reality` ARView as the **single camera/session owner**; the VRIX-maintained local fork preserves the PlatformView and extends its existing frame callback. No second camera/session is opened.
- Each capture now requests a one-shot payload from the existing ARCore `onFrame` callback: CPU RGB image, camera pose, image intrinsics, depth/ confidence when available, tracking state and timestamps. MediaPipe Interactive Segmenter runs on that RGB image. The scanner no longer combines PixelCopy with a separate camera-pose call.
- The user can refine a foreground mask with touch prompts and save each RGB image, PNG mask, mask dimensions, prompt coordinates and 4x4 camera transform.
- The trusted camera pose and RGB/depth are sourced from the same ARCore Frame callback. The manifest schema is now version 3 and records frame identity, RGB image timestamp, per-stream intrinsics, raw/automatic depth provenance, depth-image timestamp, reprojection state, and confidence availability.
- Each scan is stored under the app support directory at `vrix_scans/<scan-id>/`; temporary AR captures are staged under `vrix_scans/_captures/`.
- `scan_manifest.json` schema v3 records view index, image/mask filenames, image and mask dimensions, capture timestamp, normalized prompt, camera-pose trust state, frame identity, per-stream intrinsics, depth provenance and confidence availability.
- A scan session cannot be marked captured until at least three views are saved. The store caps a session at 80 views and uses temporary-manifest replacement.
- The scanner is launched from the Spatial Studio's real object scanning tool. The former still-camera capture path remains available as a fallback.

## ARCore depth status

The vendored package `packages/flutter_reality_vrix` configures `RAW_DEPTH_ONLY` when supported, otherwise `AUTOMATIC`, otherwise `DISABLED`. The bridge acquires `acquireCameraImage()`, `acquireRawDepthImage16Bits()` plus `acquireRawDepthConfidenceImage()` (or automatic depth fallback) from the same `Frame` object inside the existing `onFrame` callback. Plane buffers are copied before each Android Image is closed. Raw-depth reprojection is determined by comparing successive raw-depth image timestamps as documented by Google.

The legacy plugin `getCameraPose()` still exists for compatibility, but the scanner no longer calls it. The new MethodChannel request is fulfilled on a later rendered frame and does not call `session.update()` again.

Depth-image intrinsics are now derived from the same ARCore `imageIntrinsics` used by the CPU RGB capture, then scaled to the depth image dimensions. This avoids mixing GPU texture-crop calibration with the CPU RGB-D pair.

## Reconstruction and simulation status

The source now implements a bounded RGB-D reconstruction path: it reloads persisted synchronized frames, aligns depth and masks, projects masked points, fuses them into voxels, creates a voxel-derived surface, exports GLB 2.0, and generates a structured tetrahedral volume returned as `SoftBodyMeshData`. `ReconstructedVoxelMesh.bakeStaticCollider` and `PhysicsSceneService.addStaticMesh` provide a static triangle-mesh cooking path, but the current scan screen does not register that static collider; its live deformable contact path uses a bounded kinematic convex sensor proxy.

The scan screen creates the native `VrixSoftBodyFfiEngine` body through `VrixSoftBodySceneRuntime`, creates a Jolt kinematic sensor proxy, and uploads the initial surface to the existing AR renderer. A frame ticker advances Jolt and XPBD in a fixed sequence, uploads updated deformable vertices, and updates the visible contact probe. XPBD reaction forces are mapped back to point impulses on dynamic Jolt bodies. The manifest's `solverIntegrated` field remains a conservative artifact-level validation flag; it is not used as a claim of physical-device certification.

The following remain incomplete:
1. Higher-quality TSDF/Poisson/BPA or equivalent surface reconstruction and robust scan cleanup.
2. Live XPBD rendering and two-way Jolt contact/reaction feedback are wired in source; collider deformation/refresh and stable response under complex real-world contact remain to be qualified.
3. Tetrahedral element quality optimization beyond non-zero volume and conforming face incidence.
4. Independent GLB viewer validation, scan-to-ground-truth accuracy, and real-device performance/thermal acceptance.
5. EdgeSAM Android ONNX inference only after licensing, model hash, and runtime compatibility are verified; MediaPipe remains the active fallback.

## Device acceptance

The physical reference target is LG V60 ThinQ 5G (LM-F100). CI tests cannot prove ARCore depth availability, camera/AR lifecycle arbitration, depth registration, thermal behavior or reconstruction quality. Those require a connected physical device and recorded test evidence. The reconstruction/export path is implemented in source but has not been exercised against a real captured scan or opened in an independent GLB viewer in this workflow.

## Safety and data handling

Captured photos and masks remain in app-private storage. No scan uploads are performed by this feature. Do not log image bytes, file contents or user-generated object imagery.

## New calibrated data contracts (November 2026)

- `packages/flutter_reality_vrix` vendors the upstream `flutter_reality 0.1.0` public API and Android PlatformView implementation, adding a per-view MethodChannel fulfilled from the existing ARCore frame callback.
- `lib/domain/captured_frame.dart` defines the RGB-D frame boundary, depth capability state, stream-specific intrinsics and a shared ARCore frame identity.
- Frame validation rejects paused/stopped tracking, malformed intrinsics, non-finite data, non-affine poses, non-orthonormal rotations and depth payloads attached to a different ARCore frame callback.
- `DepthAligner` projects lower-resolution depth samples into RGB pixel coordinates using separate depth/RGB intrinsics and a nearest-surface z-buffer; it carries confidence through registration.
- `SegmentationMaskAligner` maps the lower-resolution segmenter output to the RGB grid using nearest-neighbor sampling.
- `MaskedPointCloudBuilder` filters by aligned segmentation mask, confidence, depth range and pixel stride, then back-projects points through the world-from-camera pose.
- `PointCloudVoxelFusion` performs bounded world-space voxel centroid reduction (default 1 cm); it is a point-cloud reducer, not a mesh reconstruction algorithm.
- Non-zero RGB image rotation is rejected until the native bridge provides an explicit image/depth registration transform.
- `ObjectScanStore` schema v3 persists RGB, masks, trusted pose, depth as little-endian float32 meters, confidence as uint8, intrinsics and frame/image timestamps.
- Unit tests cover timestamp synchronization, pose orthonormality, intrinsics, tracking state, depth registration, confidence rejection, point-cloud projection and persisted RGB-D artifacts.

ARCore raw-depth images can be reprojected from earlier depth measurements into the current frame; Google documents comparing successive raw-depth image timestamps to detect fresh measurements. Therefore the bridge carries both the current Frame timestamp and the depth Image timestamp, plus an explicit reprojected flag. The invariant is shared Frame identity, not naive equality between the RGB and raw-depth Image timestamps. See the ARCore Raw Depth guide: https://developers.google.com/ar/develop/java/depth/raw-depth.

The Android bridge and Flutter consumer are now wired in source. The CI workflow generates the Android host with `tool/bootstrap_android.sh` before dependency resolution and APK builds, so Kotlin/Gradle compilation is covered by the current PR workflow. This is not proof of physical-device depth support: LG V60 runtime evidence remains required.


## Implemented reconstruction code (November 2026)

- `lib/services/object_scan_reconstruction_service.dart` reads persisted RGB-D/mask/pose data and generates world-space masked points across depth-capable views.
- `lib/services/voxel_mesh_reconstruction.dart` builds a bounded exposed-voxel mesh, exports GLB 2.0 POSITION/NORMAL/index buffers, and exposes a Jolt static triangle-mesh collider bake method. That bake method is not currently called by the scan-screen runtime.
- `test/voxel_mesh_reconstruction_test.dart` covers a dense voxel block, sparse/over-budget rejection and GLB header/length.
- The scan screen exposes reconstruction after the capture session is completed and retains the Jolt world while the scan screen is active.
- Remaining: higher-quality TSDF/Poisson/BPA reconstruction, watertightness/normal validation on real scans, collider simplification, contact-quality tuning, and physical-device performance/thermal acceptance.


## Tetrahedral volume and indexed boundary (follow-up)

- `lib/services/voxel_tetrahedralizer.dart` now creates a conforming structured tetrahedral volume from the fused occupied voxels: six tetrahedra per voxel, shared lattice vertices, a shared-face incidence map, rejection of non-manifold faces, non-zero rest-volume checks, and centering into object-local metres for the XPBD contract.
- The boundary is extracted from singly incident tetrahedral faces, oriented outward using each element's opposite vertex, and exported as an indexed surface. The indexed boundary feeds the XPBD deformable renderer; static Jolt mesh baking is available as a separate API but is not wired into the live scan runtime.
- `test/voxel_tetrahedralizer_test.dart` checks one-voxel and adjacent-voxel topology, boundary counts, volume validation, and budget rejection.
- The scan manifest records tetrahedral element counts and min/max six-volume. `solverIntegrated` remains false in the manifest because a generated mesh/runtime session is not equivalent to a validated Jolt↔XPBD coupled simulation.

Quality boundary: this is a structured voxel tetrahedralization, **not** constrained-Delaunay or quality-optimized tetrahedral meshing. The surface is still voxel-derived and can be blocky; it is not a TSDF/Poisson reconstruction. The generated tetrahedra are validated for finite non-zero rest volume and face incidence, but no arbitrary-shape aspect-ratio optimization, scan-to-ground-truth accuracy score, or device-derived quality acceptance has been established. Real captured scans and the target LG V60 remain required for those claims.


## Reconstruction transaction hardening (2026-12-22)

- Jolt native-world construction now occurs inside the scan reconstruction transaction. If the native library or ABI is unavailable, the screen reports the failure, releases the busy state, and does not leave the scan workflow stuck before its cleanup handler.
- Reconstruction parameters are validated before depth processing: voxel size and maximum depth must be finite and positive, and pixel stride is bounded.
- Manifest-provided image, mask, depth and confidence filenames are restricted to safe flat filenames before they are resolved inside the scan session directory. Invalid path components are rejected rather than read from outside the scan folder.
- Existing reconstruction remains explicitly a bounded voxel preview with structured tetrahedralization. This hardening does not claim photogrammetry-grade surfaces, production mesh colliders, or physical-device validation.

## XPBD surface-contact foundation (2026-11-17)

The native XPBD backend exposes per-vertex unilateral surface-contact constraints:
- `vrix_soft_body_set_contact` accepts a rigid-surface point, outward normal, friction coefficient and compliance. Normals are normalized and invalid geometry/material values are rejected.
- The solver applies a non-negative XPBD normal multiplier, so contact cannot pull the soft vertex toward the rigid surface.
- Tangential positional friction is clamped by the Coulomb bound `mu * lambda_normal`; it is not a fluid/adhesion model.
- `vrix_soft_body_read_reaction_forces` returns the accumulated opposite contact reaction in newtons, packed XYZ per vertex, and clears the readback.
- Dart FFI exposes set/clear contact and reaction readback. Position, velocity, and reaction native buffers are allocated once per body and reused for reads; Dart result lists are still copied for API safety.
- Contact multipliers are reset at each fixed XPBD substep (not carried across timesteps). Reaction-force readback averages the samples accumulated since the previous read, then clears its per-vertex sample counters; this keeps the reported unit as newtons when the UI polls less frequently than the solver steps.
- Native regression coverage now also clears an active contact and verifies that stale reaction forces do not survive contact removal.
- `PhysicsSceneService.applyImpulseAtPoint` now exposes Jolt's generated `JPH_BodyInterface_AddImpulse2` binding for dynamic bodies. It accepts a world-space point and impulse, so Jolt can generate angular response as well as linear response.

The native host smoke test now exercises a penetrating vertex against a plane, checks finite state/non-penetration, and verifies a finite reaction force.

**Current coupling boundary:** `CoupledSoftBodyPhysics` now queries the Jolt sensor proxy each frame, maps overlap points/normals into XPBD-local coordinates, retains up to four stable rigid-body contact slots per XPBD vertex, clears stale slots, and applies each XPBD reaction as a point impulse to dynamic Jolt bodies. The proxy is rebuilt from bounded samples of the live XPBD surface. This is a source-integrated two-way coupling path, but it is not a full deformable collision manifold or a device-validated physical solver. Complex contact stability, mesh/collider quality and device performance still need qualification.


## Follow-up hardening (2026-12-22)

- Session filename validation now rejects a single backslash as well as forward slashes and non-flat path components, closing the remaining Windows-style path separator case.
- GLB vertex normals are accumulated from unnormalized triangle cross products and normalized per vertex, producing area-weighted normals instead of allowing the last adjacent triangle to overwrite the normal.
- The current scan contact proxy remains a bounded kinematic convex hull (up to 4,096 sampled vertices); it is not a cooked deforming triangle-mesh collider. Imported GLB source geometry is not yet decoded into per-asset Jolt collider geometry.


## Runtime and catalog follow-up (2026-12-22)

- Deformable contact assignment now builds a per-step spatial hash of XPBD vertices and searches only the 27 neighboring cells around each Jolt overlap point. This replaces a full linear vertex scan per overlap while preserving exact nearest-vertex selection within the configured contact radius.
- Reconstruction now validates the manifest schema, session identity, captured status and declared view count before reading any stored frame. Each reconstructed RGB-D frame is explicitly validated against the synchronized pose, timestamps, intrinsics and depth payload contract.
- Initial scan-session creation rolls back its newly created directory if the first manifest cannot be committed.
- Catalog import and deletion now reject a single backslash in model and dependency paths, in addition to the existing traversal and URI checks.


## Capture payload validation follow-up (2026-12-22)

- Captured source and mask dimensions are capped by a 16-megapixel pixel budget in addition to per-axis limits.
- Foreground masks are checked for the PNG signature, IHDR marker and declared dimensions before storage. Reconstruction repeats the PNG header and allocation-budget checks before asking the image codec to decode persisted mask bytes.
- Mask image codecs and decoded images are now released through a finally path even when decoding or alignment fails.
