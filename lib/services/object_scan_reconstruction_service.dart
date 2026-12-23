import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:vector_math/vector_math_64.dart';

import '../domain/captured_frame.dart';
import 'object_scan_store.dart';
import 'voxel_mesh_reconstruction.dart';
import 'voxel_tetrahedralizer.dart';

class ObjectScanReconstructionResult {
  const ObjectScanReconstructionResult({
    required this.mesh,
    required this.tetrahedralization,
    required this.glbFile,
    required this.inputViewCount,
    required this.inputPointCount,
    required this.voxelPointCount,
  });

  final ReconstructedVoxelMesh mesh;
  final TetrahedralizedScan tetrahedralization;
  final File glbFile;
  final int inputViewCount;
  final int inputPointCount;
  final int voxelPointCount;
}

/// Loads the durable RGB-D scan, rebuilds a bounded point cloud in world
/// coordinates, creates a conservative voxel surface and exports GLB.
class ObjectScanReconstructionService {
  const ObjectScanReconstructionService();

  Future<ObjectScanReconstructionResult> reconstruct(
    ObjectScanSession session, {
    double voxelSizeMeters = 0.015,
    double maximumDepthMeters = 4.0,
    int pixelStride = 3,
  }) async {
    if (!session.isComplete) {
      throw StateError('Finish the capture session before reconstruction.');
    }
    if (!voxelSizeMeters.isFinite || voxelSizeMeters <= 0 ||
        !maximumDepthMeters.isFinite || maximumDepthMeters <= 0 ||
        pixelStride < 1 || pixelStride > 64) {
      throw ArgumentError(
        'Reconstruction voxel size, depth limit and pixel stride must be positive and within supported bounds.',
      );
    }
    final manifestFile = File(session.manifestPath);
    final decodedManifest = jsonDecode(await manifestFile.readAsString());
    if (decodedManifest is! Map<String, dynamic>) {
      throw const FormatException('Scan manifest root must be a JSON object.');
    }
    final manifest = decodedManifest;
    if (manifest['schemaVersion'] != 3 ||
        manifest['id'] != session.id ||
        manifest['status'] != 'captured') {
      throw const FormatException(
        'Scan manifest identity, schema or completion state is invalid.',
      );
    }
    final views = manifest['views'] as List<dynamic>? ?? const [];
    final declaredViewCount = manifest['viewCount'];
    if (declaredViewCount is! int ||
        declaredViewCount != views.length ||
        views.length != session.viewCount ||
        views.length < 3 ||
        views.length > 80) {
      throw const FormatException('Scan manifest view count is inconsistent or outside supported limits.');
    }
    final allPoints = <Vector3>[];
    var depthViews = 0;

    for (final raw in views) {
      final view = Map<String, dynamic>.from(raw as Map);
      final depthMap = view['depthMap'];
      if (depthMap == null) continue;
      final depthInfo = Map<String, dynamic>.from(depthMap as Map);
      final width = (depthInfo['width'] as num).toInt();
      final height = (depthInfo['height'] as num).toInt();
      if (width <= 0 || height <= 0 || width * height > 16000000) {
        throw const FormatException('Stored depth dimensions exceed reconstruction limits.');
      }
      final depthFile = _sessionFile(session.directory, depthInfo['file'], 'depth');
      final confidenceFile = _sessionFile(session.directory, depthInfo['confidenceFile'], 'confidence');
      final bytes = await depthFile.readAsBytes();
      if (bytes.length != width * height * 4) {
        throw const FormatException('Stored depth buffer is truncated.');
      }
      final depthData = ByteData.sublistView(bytes);
      final values = Float32List(width * height);
      for (var i = 0; i < values.length; i++) {
        values[i] = depthData.getFloat32(i * 4, Endian.little);
      }
      var confidence = await confidenceFile.readAsBytes();
      final confidenceAvailable = depthInfo['confidenceAvailable'] as bool? ?? false;
      if (confidence.length != width * height) {
        throw const FormatException('Stored confidence buffer is truncated.');
      }
      // AUTOMATIC depth may not expose a confidence plane. Use a neutral
      // acceptance mask for geometry filtering, while retaining provenance.
      if (!confidenceAvailable) confidence = Uint8List(width * height)..fillRange(0, width * height, 255);

      final rgbIntrinsics = _intrinsics(view['rgbIntrinsics']);
      final depthIntrinsics = _intrinsics(depthInfo['intrinsics']);
      final poseValues = (view['cameraPose'] as List<dynamic>?)
          ?.map((v) => (v as num).toDouble()).toList(growable: false);
      if (poseValues == null || poseValues.length != 16) {
        throw const FormatException('A synchronized camera pose is missing from a depth view.');
      }
      final frameTimestamp = (view['frameTimestampNs'] as num?)?.toInt() ?? 0;
      final rgbTimestamp = (view['rgbTimestampNs'] as num?)?.toInt() ?? 0;
      final imageFile = _sessionFile(session.directory, view['image'], 'image');
      final rgbBytes = await imageFile.readAsBytes();
      final support = depthInfo['isRaw'] == true
          ? VrixDepthSupport.rawOnly
          : VrixDepthSupport.automatic;
      final frame = CapturedFrame(
        rgbBytes: rgbBytes,
        frameTimestampNs: frameTimestamp,
        rgbTimestampNs: rgbTimestamp,
        rgbIntrinsics: rgbIntrinsics,
        cameraPose: Float64List.fromList(poseValues),
        trackingState: VrixTrackingState.tracking,
        depthSupport: support,
        depth: DepthFrame(
          valuesMeters: values,
          confidence: Uint8List.fromList(confidence),
          width: width,
          height: height,
          frameTimestampNs: frameTimestamp,
          imageTimestampNs: (depthInfo['imageTimestampNs'] as num).toInt(),
          intrinsics: depthIntrinsics,
          isRaw: depthInfo['isRaw'] as bool? ?? false,
          isReprojected: depthInfo['isReprojected'] as bool? ?? false,
          confidenceAvailable: confidenceAvailable,
        ),
      )..validate(requireDepth: true);

      final maskFile = _sessionFile(session.directory, view['mask'], 'mask');
      final maskBytes = await maskFile.readAsBytes();
      const pngSignature = <int>[137, 80, 78, 71, 13, 10, 26, 10];
      const ihdr = <int>[73, 72, 68, 82];
      if (maskBytes.length < 24) {
        throw const FormatException('Stored segmentation mask is not a valid PNG.');
      }
      for (var i = 0; i < pngSignature.length; i++) {
        if (maskBytes[i] != pngSignature[i]) {
          throw const FormatException('Stored segmentation mask is not a valid PNG.');
        }
      }
      for (var i = 0; i < ihdr.length; i++) {
        if (maskBytes[12 + i] != ihdr[i]) {
          throw const FormatException('Stored segmentation mask has no valid IHDR chunk.');
        }
      }
      final maskHeader = ByteData.sublistView(maskBytes, 16, 24);
      final declaredMaskWidth = maskHeader.getUint32(0, Endian.big);
      final declaredMaskHeight = maskHeader.getUint32(4, Endian.big);
      if (declaredMaskWidth < 1 ||
          declaredMaskHeight < 1 ||
          declaredMaskWidth > 12000 ||
          declaredMaskHeight > 12000 ||
          declaredMaskWidth * declaredMaskHeight > 16000000) {
        throw const FormatException('Stored segmentation mask exceeds the decode budget.');
      }
      final codec = await ui.instantiateImageCodec(maskBytes);
      ui.Image? maskImage;
      try {
        final imageFrame = await codec.getNextFrame();
        maskImage = imageFrame.image;
        if (maskImage.width > 12000 ||
            maskImage.height > 12000 ||
            maskImage.width * maskImage.height > 16000000) {
          throw const FormatException('Decoded segmentation mask exceeds the image budget.');
        }
        final rgba = await maskImage.toByteData(format: ui.ImageByteFormat.rawRgba);
        if (rgba == null) throw StateError('Unable to decode a saved segmentation mask.');
        final alpha = Uint8List(maskImage.width * maskImage.height);
        final data = rgba.buffer.asUint8List(rgba.offsetInBytes, rgba.lengthInBytes);
        for (var i = 0; i < alpha.length; i++) {
          alpha[i] = data[i * 4 + 3];
        }
        final alignedMask = const SegmentationMaskAligner().alignNearestNeighbor(
          mask: alpha,
          maskWidth: maskImage.width,
          maskHeight: maskImage.height,
          rgbWidth: rgbIntrinsics.width,
          rgbHeight: rgbIntrinsics.height,
        );
        allPoints.addAll(const MaskedPointCloudBuilder().build(
          frame: frame,
          rgbMask: alignedMask,
          minimumConfidence: confidenceAvailable ? 0.35 : 0,
          maximumDepthMeters: maximumDepthMeters,
          pixelStride: pixelStride,
        ));
      } finally {
        maskImage?.dispose();
        codec.dispose();
      }
      depthViews++;
    }

    if (depthViews < 3) {
      throw StateError('At least three views with synchronized depth are required; found $depthViews.');
    }
    if (allPoints.length < 8) {
      throw StateError('Too few valid masked depth points. Retake views with better lighting and depth coverage.');
    }
    final fused = const PointCloudVoxelFusion().downsample(
      allPoints,
      voxelSizeMeters: voxelSizeMeters,
      maximumOutputPoints: 200000,
    );
    final mesh = const VoxelMeshReconstructor().reconstruct(
      fused,
      voxelSizeMeters: voxelSizeMeters,
      maximumOccupiedVoxels: 10000,
      maximumSurfaceFaces: 25000,
    );
    final tetrahedralization = const VoxelTetrahedralizer().tetrahedralize(
      fused,
      voxelSizeMeters: voxelSizeMeters,
      maximumOccupiedVoxels: 10000,
      maximumTetrahedra: 60000,
    );
    final glb = File('${session.directory.path}/reconstruction.glb');
    await mesh.exportGlb(glb);

    manifest['reconstruction'] = {
      'status': 'voxel_surface_preview_with_tetrahedral_volume',
      'algorithm': 'registered-rgbd-voxel-volume-tetrahedralization-boundary',
      'isPhotogrammetry': false,
      'isProductionSurface': false,
      'output': 'reconstruction.glb',
      'collider': 'reconstruction.glb',
      'inputViews': views.length,
      'depthViews': depthViews,
      'inputPoints': allPoints.length,
      'fusedPoints': fused.length,
      'vertices': mesh.vertices.length,
      'triangles': mesh.triangleCount,
      'tetrahedralization': {
        'status': 'validated_structured_voxel_tetrahedra',
        'vertices': tetrahedralization.vertexCount,
        'tetrahedra': tetrahedralization.tetrahedronCount,
        'boundaryTriangles': tetrahedralization.boundaryFaceCount,
        'minimumSixVolume': tetrahedralization.minimumAbsoluteSixVolume,
        'maximumSixVolume': tetrahedralization.maximumAbsoluteSixVolume,
        'solverIntegrated': false,
        'note': 'Structured voxel tetrahedralization; not constrained-Delaunay or quality-optimized for arbitrary boundaries.',
      },
      'voxelSizeMeters': voxelSizeMeters,
      'note': 'Conservative voxel surface and static collider preview. Validate scan coverage and geometry on-device before production use.',
    };
    final temporary = File('${session.manifestPath}.tmp');
    await temporary.writeAsString(jsonEncode(manifest), flush: true);
    await temporary.rename(session.manifestPath);
    return ObjectScanReconstructionResult(
      mesh: mesh,
      tetrahedralization: tetrahedralization,
      glbFile: glb,
      inputViewCount: views.length,
      inputPointCount: allPoints.length,
      voxelPointCount: fused.length,
    );
  }



  File _sessionFile(Directory directory, Object? rawName, String label) {
    if (rawName is! String ||
        rawName.isEmpty ||
        rawName == '.' ||
        rawName == '..' ||
        rawName.contains('/') ||
        rawName.contains(r'\') ||
        !RegExp(r'^[A-Za-z0-9_.-]+$').hasMatch(rawName)) {
      throw FormatException('Stored $label filename is invalid.');
    }
    return File('${directory.path}/$rawName');
  }

  CameraIntrinsics _intrinsics(Object? raw) {
    final value = Map<String, dynamic>.from(raw as Map);
    return CameraIntrinsics(
      fx: (value['fx'] as num).toDouble(),
      fy: (value['fy'] as num).toDouble(),
      cx: (value['cx'] as num).toDouble(),
      cy: (value['cy'] as num).toDouble(),
      width: (value['width'] as num).toInt(),
      height: (value['height'] as num).toInt(),
    );
  }
}
