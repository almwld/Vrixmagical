import 'dart:async';

import 'package:flutter_reality/ar_flutter_plugin.dart';
import 'package:flutter_reality/datatypes/config_planedetection.dart';
import 'package:flutter_reality/datatypes/node_types.dart';
import 'package:flutter_reality/managers/ar_anchor_manager.dart';
import 'package:flutter_reality/managers/ar_location_manager.dart';
import 'package:flutter_reality/managers/ar_object_manager.dart';
import 'package:flutter_reality/managers/ar_session_manager.dart';
import 'package:flutter_reality/models/ar_anchor.dart';
import 'package:flutter_reality/models/ar_hittest_result.dart';
import 'package:flutter_reality/models/ar_node.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vector_math/vector_math_64.dart' show Matrix4, Quaternion, Vector3;

import '../../app/app_theme.dart';
import '../../domain/vrix_object.dart';
import '../../services/physics_scene_service.dart';
import '../../services/lg_wing_deck_service.dart';
import '../../services/model_arabic_labels.dart';
import '../../services/ar_session_hand_perception.dart';
import '../../services/vrix_settings_store.dart';

class _PlacedAsset {
  const _PlacedAsset({
    required this.anchor,
    required this.node,
    required this.anchorWorldTransform,
    required this.bodyId,
    required this.floorBodyId,
    required this.identity,
  });

  final ARPlaneAnchor anchor;
  final ARNode node;
  final Matrix4 anchorWorldTransform;
  final String bodyId;
  final String floorBodyId;
  final VrixObject identity;
}

class ArSceneScreen extends StatefulWidget {
  const ArSceneScreen({super.key, this.modelPath, this.objectIdentity});

  final String? modelPath;
  final VrixObject? objectIdentity;

  @override
  State<ArSceneScreen> createState() => _ArSceneScreenState();
}

class _ArSceneScreenState extends State<ArSceneScreen>
    with WidgetsBindingObserver {
  ARSessionManager? _session;
  ARObjectManager? _objects;
  ARAnchorManager? _anchors;
  PhysicsSceneService? _physics;
  Timer? _physicsTimer;
  DateTime? _lastPhysicsFrame;
  DateTime? _lastArSync;
  final List<_PlacedAsset> _placed = [];
  final Set<String> _manuallyControlledNodes = <String>{};
  String _status = 'بانتظار تهيئة الواقع المعزز…';
  bool _busy = false;
  bool _physicsFaultReported = false;
  bool _physicsEnabled = true;
  ArSessionHandPerception? _handPerception;
  bool _handTrackingEnabled = false;
  bool _handTrackingPending = false;
  bool _wingDeckEnabled = true;
  bool _settingsReady = false;
  double _touchThreshold = 0.18;
  int _telemetryFrames = 0;
  DateTime _telemetryWindow = DateTime.now();

  static const _sampleModel =
      'https://raw.githubusercontent.com/KhronosGroup/glTF-Sample-Assets/main/Models/Duck/glTF-Binary/Duck.glb';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_loadRuntimeSettings());
  }

  Future<void> _loadRuntimeSettings() async {
    try {
      final values = await VrixSettingsStore.load();
      if (!mounted) return;
      setState(() {
        _physicsEnabled = values['physics'] as bool? ?? true;
        _handTrackingEnabled = false; // Start MediaPipe only after ARCore is ready.
        _handTrackingPending = values['hand'] == true;
        _wingDeckEnabled = values['wing'] as bool? ?? true;
        _touchThreshold = (values['touch'] as num?)?.toDouble().clamp(0.0, 1.0).toDouble() ?? 0.18;
        _settingsReady = true;
      });
      _showWingDeckIfEnabled();
      if (_handTrackingPending && _session != null) {
        _handTrackingPending = false;
        unawaited(_toggleArHandTracking());
      }
    } catch (error) {
      if (mounted) setState(() => _status = 'تعذّر تحميل إعدادات المحرك: $error');
    }
  }

  void _showWingDeckIfEnabled() {
    if (!_settingsReady || !_wingDeckEnabled || _session == null) return;
    unawaited(LgWingDeckService.instance.show(onAction: _onWingDeckAction));
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _startPhysicsTicker();
      if (_handTrackingEnabled) unawaited(_resumeArHandTracking());
    } else {
      _stopPhysicsTicker();
      _physics?.resetAccumulator();
      unawaited(_handPerception?.stop() ?? Future<void>.value());
    }
  }

  void _onCreated(
    ARSessionManager session,
    ARObjectManager objects,
    ARAnchorManager anchors,
    ARLocationManager locations,
  ) {
    _session = session;
    _objects = objects;
    _anchors = anchors;
    _showWingDeckIfEnabled();
    if (_settingsReady && _handTrackingPending) {
      _handTrackingPending = false;
      unawaited(_toggleArHandTracking());
    }
    session.onPlaneOrPointTap = _onSurfaceTap;
    session.onPlaneDetected = (count) {
      if (mounted) setState(() => _status = 'تم اكتشاف $count سطحاً');
    };
    session.onError = (error) {
      if (mounted) setState(() => _status = 'خطأ AR: $error');
    };
    objects.onError = (error) {
      if (mounted) setState(() => _status = 'خطأ المجسم: $error');
    };
    anchors.onError = (error) {
      if (mounted) setState(() => _status = 'خطأ التثبيت: $error');
    };
    objects.onPanStart = _onNodeInteractionStart;
    objects.onRotationStart = _onNodeInteractionStart;
    objects.onPanEnd = _onNodeInteractionEnd;
    objects.onRotationEnd = _onNodeInteractionEnd;

    session.onInitialize(
      showPlanes: true,
      showFeaturePoints: false,
      handleTaps: true,
      handlePans: true,
      handleRotation: true,
    );
    objects.onInitialize();

    // Keep AR camera/session startup independent from the native Jolt runtime.
    // Jolt loads a platform FFI library and allocates a native world; doing that
    // while the PlatformView is being created can terminate the whole process on
    // devices where native loading/initialization is incompatible. Initialize it
    // only after the user explicitly places the first object.
    if (mounted) {
      setState(() {
        _status = widget.modelPath == null ? 'كاميرا الواقع المعزز جاهزة · اضغط سطحاً لإضافة النموذج التجريبي.' : 'جاهز لإدراج المجسم المحلي عند لمس سطح مكتشف.';
      });
    }
  }

  void _startPhysicsTicker() {
    if (_physics == null || _physicsTimer != null) return;
    _lastPhysicsFrame = DateTime.now();
    _lastArSync = null;
    _physicsTimer = Timer.periodic(
      const Duration(milliseconds: 16),
      (_) => _advancePhysics(),
    );
  }

  void _stopPhysicsTicker() {
    _physicsTimer?.cancel();
    _physicsTimer = null;
    _lastPhysicsFrame = null;
    _lastArSync = null;
  }

  void _advancePhysics() {
    final physics = _physics;
    if (physics == null || physics.isDisposed) return;
    final now = DateTime.now();
    final previous = _lastPhysicsFrame;
    _lastPhysicsFrame = now;
    if (previous == null) return;

    _telemetryFrames++;
    final elapsed = now.difference(_telemetryWindow);
    if (elapsed >= const Duration(seconds: 1)) {
      final fps = _telemetryFrames / elapsed.inMicroseconds * Duration.microsecondsPerSecond;
      _telemetryFrames = 0;
      _telemetryWindow = now;
      unawaited(_sendWingTelemetry(fps));
    }

    try {
      if (_physicsEnabled) {
        physics.advance(
          now.difference(previous).inMicroseconds / Duration.microsecondsPerSecond,
        );
      }
      // Drain native events every frame so native buffers cannot grow.
      physics.drainEvents();
      if (!_physicsEnabled) return;
      // ARNode writes cross a platform channel; cap renderer sync to 30 Hz.
      final lastSync = _lastArSync;
      if (lastSync != null &&
          now.difference(lastSync) < const Duration(milliseconds: 33)) {
        return;
      }
      _lastArSync = now;
      final activeTransforms = physics.activeBodyTransforms();
      for (final asset in _placed) {
        if (_manuallyControlledNodes.contains(asset.node.name)) continue;
        final worldTransform = activeTransforms[asset.bodyId];
        if (worldTransform == null) continue;
        final anchorInverse = Matrix4.copy(asset.anchorWorldTransform)..invert();
        final localTransform = anchorInverse..multiply(worldTransform);
        final localPosition = Vector3.zero();
        final localRotation = Quaternion.identity();
        final localScale = Vector3.zero();
        localTransform.decompose(localPosition, localRotation, localScale);
        final renderTransform = Matrix4.compose(
          localPosition,
          localRotation,
          asset.node.scale,
        );
        if (_matricesDiffer(asset.node.transform, renderTransform)) {
          asset.node.transform = renderTransform;
        }
      }
    } catch (error) {
      _stopPhysicsTicker();
      if (!_physicsFaultReported && mounted) {
        _physicsFaultReported = true;
        setState(() => _status = 'توقفت محاكاة الفيزياء لحماية المشهد: $error');
      }
    }
  }

  void _onWingDeckAction(String action, Map<String, Object?> data) {
    switch (action) {
      case 'togglePhysics':
        setState(() {
          _physicsEnabled = !_physicsEnabled;
          _status = _physicsEnabled ? 'تم تشغيل محاكاة Jolt.' : 'تم إيقاف محاكاة Jolt مؤقتاً.';
        });
        _physics?.resetAccumulator();
        unawaited(VrixSettingsStore.save({'physics': _physicsEnabled}));
        unawaited(_sendWingTelemetry(0));
        break;
      case 'touchThreshold':
        final value = data['value'];
        if (value is num) {
          _touchThreshold = value.toDouble().clamp(0.0, 1.0).toDouble();
          unawaited(VrixSettingsStore.save({'touch': _touchThreshold}));
        }
        break;
      case 'handTrackingInfo':
        unawaited(_toggleArHandTracking());
        break;
      case 'scanInfo':
        setState(() { _status = 'مسح RGB-D ودمج النقاط وإعادة بناء شبكة GLB متاح من وحدة المسح؛ تحقق من نتيجة كل مسح قبل التصدير.'; });
        break;
      case 'hideDeck':
        unawaited(LgWingDeckService.instance.hide());
        break;
    }
  }

  Future<void> _toggleArHandTracking() async {
    if (_handTrackingEnabled) {
      _handTrackingEnabled = false;
      final controller = _handPerception;
      _handPerception = null;
      await controller?.dispose();
      unawaited(VrixSettingsStore.save({'hand': false}));
      if (mounted) setState(() => _status = 'تم إيقاف تتبع اليد داخل جلسة AR.');
      return;
    }
    final session = _session;
    if (session == null) {
      if (mounted) setState(() => _status = 'انتظر اكتمال تهيئة جلسة AR قبل تشغيل تتبع اليد.');
      return;
    }
    final controller = ArSessionHandPerception(
      pinchCloseThreshold: _touchThreshold.clamp(0.05, 0.44).toDouble(),
      onObservation: _onArHandObservation,
      onError: (error) {
        if (mounted) setState(() => _status = 'تعذّر تحليل إطار AR بواسطة MediaPipe: $error');
      },
    );
    try {
      await controller.start(session);
      if (!mounted) {
        await controller.dispose();
        return;
      }
      _handPerception = controller;
      _handTrackingEnabled = true;
      unawaited(VrixSettingsStore.save({'hand': true}));
      setState(() => _status = 'MediaPipe متصل بكاميرا ARCore نفسها · أظهر يدك أمام الكاميرا.');
    } catch (error) {
      await controller.dispose();
      if (mounted) setState(() => _status = 'فشل تشغيل MediaPipe داخل AR: $error');
    }
  }

  Future<void> _resumeArHandTracking() async {
    final session = _session;
    final controller = _handPerception;
    if (session == null || controller == null || controller.isRunning) return;
    try {
      await controller.start(session);
    } catch (error) {
      if (mounted) setState(() => _status = 'تعذّر استئناف تتبع اليد بعد العودة إلى AR: $error');
    }
  }

  void _onArHandObservation(ArHandObservation observation) {
    if (!mounted || !_handTrackingEnabled) return;
    for (final hand in observation.hands) {
      if (!hand.isPinching) continue;
      final tip = hand.indexTipWorld;
      if (tip == null) {
        setState(() => _status = 'تم رصد قبضة ${hand.handedness}، لكن العمق غير متاح لتحديد نقطة التلامس ثلاثية الأبعاد.');
      } else {
        setState(() => _status =
            'تلامس ${hand.handedness} ثلاثي الأبعاد · '
            'X ${tip.x.toStringAsFixed(2)}m · '
            'Y ${tip.y.toStringAsFixed(2)}m · '
            'Z ${tip.z.toStringAsFixed(2)}m');
      }
      return;
    }
  }

  Future<void> _sendWingTelemetry(double fps) {
    return LgWingDeckService.instance.updateTelemetry(
      fps: fps,
      placedObjects: _placed.length,
      physicsEnabled: _physicsEnabled,
      physicsLabel: _physics?.engineLabel ?? 'Jolt غير متاح',
      touchThreshold: _touchThreshold,
    );
  }
  bool _matricesDiffer(Matrix4 current, Matrix4 next) {
    for (var i = 0; i < 16; i++) {
      if ((current.storage[i] - next.storage[i]).abs() > 1e-4) {
        return true;
      }
    }
    return false;
  }

  void _onNodeInteractionStart(String nodeName) {
    _manuallyControlledNodes.add(nodeName);
  }

  void _onNodeInteractionEnd(String nodeName, Matrix4 localTransform) {
    _manuallyControlledNodes.remove(nodeName);
    final physics = _physics;
    if (physics == null || physics.isDisposed) return;
    for (final asset in _placed) {
      if (asset.node.name != nodeName) continue;
      if (asset.bodyId.isEmpty) break;
      final worldTransform = Matrix4.copy(asset.anchorWorldTransform)
        ..multiply(localTransform);
      physics.setBodyWorldTransform(asset.bodyId, worldTransform);
      physics.resetAccumulator();
      break;
    }
  }

  Future<void> _onSurfaceTap(List<ARHitTestResult> hits) async {
    if (_busy || hits.isEmpty) return;
    final hit = hits.first;
    final anchors = _anchors;
    final objects = _objects;
    if (anchors == null || objects == null) return;

    setState(() {
      _busy = true;
      _status = 'جارٍ تثبيت الأصل الرقمي…';
    });
    final anchorTransform = Matrix4.copy(hit.worldTransform);
    final anchor = ARPlaneAnchor(transformation: hit.worldTransform);
    String? floorBodyId;
    String? dynamicBodyId;
    ARNode? createdNode;
    var anchorWasAdded = false;

    try {
      final anchored = await anchors.addAnchor(anchor);
      if (anchored != true) {
        if (mounted) setState(() => _status = 'تعذّر تثبيت الجسم على هذا السطح.');
        return;
      }
      anchorWasAdded = true;

      final modelExtension =
          widget.modelPath?.split('.').last.toLowerCase();
      final sourceTransform = widget.objectIdentity?.transform;
      final initialTransform = sourceTransform == null
          ? Matrix4.compose(
              Vector3(0, 0.16, 0),
              Quaternion.identity(),
              Vector3.all(0.12),
            )
          : Matrix4.compose(
              Vector3(
                sourceTransform.position[0],
                sourceTransform.position[1],
                sourceTransform.position[2],
              ),
              Quaternion(
                sourceTransform.rotation[0],
                sourceTransform.rotation[1],
                sourceTransform.rotation[2],
                sourceTransform.rotation[3],
              )..normalize(),
              Vector3(
                sourceTransform.scale[0],
                sourceTransform.scale[1],
                sourceTransform.scale[2],
              ),
            );
      final node = ARNode(
        type: widget.modelPath == null
            ? NodeType.webGLB
            : modelExtension == 'gltf'
                ? NodeType.fileSystemAppSupportGLTF2
                : NodeType.fileSystemAppFolderGLB,
        uri: widget.modelPath ?? _sampleModel,
        transformation: initialTransform,
      );
      createdNode = node;
      final added = await objects.addNode(node, planeAnchor: anchor);
      if (added != true) {
        await anchors.removeAnchor(anchor);
        if (mounted) setState(() => _status = 'تعذّر تحميل النموذج ثلاثي الأبعاد.');
        return;
      }

      final sourceIdentity = widget.objectIdentity;
      final identity = VrixObject(
        id: node.name,
        source: sourceIdentity?.source ?? ObjectSource.library,
        displayName: sourceIdentity?.displayName ??
            (widget.modelPath == null
                ? 'بطة'
                : ModelArabicLabels.displayName(
                    widget.modelPath!.split('/').last
                        .replaceAll('.glb', '')
                        .replaceAll('.gltf', ''),
                  )),
        meshPath: sourceIdentity?.meshPath ?? widget.modelPath ?? _sampleModel,
        physics: sourceIdentity?.physics ??
            const PhysicsProfile(
              mass: 1,
              collider: ColliderShape.box,
              halfExtents: [0.07, 0.06, 0.09],
              friction: 0.65,
              restitution: 0.08,
            ),
        tags: sourceIdentity?.tags ?? const ['duck', 'bird', 'sample', 'movable'],
        transform: sourceIdentity?.transform ?? const VrixTransform(),
        metadata: sourceIdentity?.metadata ??
            const {'assetKind': 'sample', 'format': 'glb'},
      );

      var physics = _physics;
      if (physics == null) {
        try {
          physics = PhysicsSceneService();
          _physics = physics;
          _startPhysicsTicker();
        } catch (error) {
          // A native physics failure must not roll back an otherwise successful
          // AR placement or take down the camera session.
          physics = null;
          if (mounted) {
            setState(() => _status = 'تم تثبيت المجسم · تعذرت تهيئة Jolt: $error');
          }
        }
      }
      if (physics != null && !physics.isDisposed) {
        final profile = identity.physics;
        final hasCookedCollider = profile.collider != ColliderShape.none &&
            profile.collider != ColliderShape.triangleMesh;
        if (hasCookedCollider) {
          floorBodyId = 'floor_${node.name}';
          dynamicBodyId = 'body_${node.name}';

          final planeNormal = Vector3(
            anchorTransform[4],
            anchorTransform[5],
            anchorTransform[6],
          );
          if (planeNormal.length2 > 1e-8) {
            planeNormal.normalize();
          } else {
            planeNormal.setValues(0, 1, 0);
          }

          final floorTransform = Matrix4.copy(anchorTransform)
            ..setTranslation(
              anchorTransform.getTranslation() - planeNormal * 0.025,
            );
          final bodyTransform = Matrix4.copy(anchorTransform)
            ..multiply(node.transform);
          physics.addStaticBox(
            id: floorBodyId,
            worldTransform: floorTransform,
            halfExtents: Vector3(2, 0.025, 2),
            friction: 0.9,
          );

          final nodeScale = node.scale;
          final physicsScale = sourceIdentity == null
              ? Vector3.all(1)
              : nodeScale;
          final halfExtents = Vector3(
            profile.halfExtents[0] * physicsScale.x,
            profile.halfExtents[1] * physicsScale.y,
            profile.halfExtents[2] * physicsScale.z,
          );
          final radialScale = physicsScale.x > physicsScale.z
              ? physicsScale.x
              : physicsScale.z;
          final hullVertices = <Vector3>[
            for (final x in [-halfExtents.x, halfExtents.x])
              for (final y in [-halfExtents.y, halfExtents.y])
                for (final z in [-halfExtents.z, halfExtents.z])
                  Vector3(x, y, z),
          ];

          if (profile.isStatic) {
            switch (profile.collider) {
              case ColliderShape.box:
                physics.addStaticBox(
                  id: dynamicBodyId,
                  worldTransform: bodyTransform,
                  halfExtents: halfExtents,
                  friction: profile.friction,
                  restitution: profile.restitution,
                );
              case ColliderShape.sphere:
                physics.addStaticSphere(
                  id: dynamicBodyId,
                  worldTransform: bodyTransform,
                  radius: profile.radius * radialScale,
                  friction: profile.friction,
                  restitution: profile.restitution,
                );
              case ColliderShape.capsule:
                physics.addStaticCapsule(
                  id: dynamicBodyId,
                  worldTransform: bodyTransform,
                  radius: profile.radius * radialScale,
                  halfHeight: profile.halfHeight * physicsScale.y,
                  friction: profile.friction,
                  restitution: profile.restitution,
                );
              case ColliderShape.convexHull:
                physics.addStaticConvexHull(
                  id: dynamicBodyId,
                  worldTransform: bodyTransform,
                  vertices: hullVertices,
                  friction: profile.friction,
                );
              case ColliderShape.triangleMesh:
              case ColliderShape.none:
                break;
            }
          } else {
            switch (profile.collider) {
              case ColliderShape.box:
                physics.addDynamicBox(
                  id: dynamicBodyId,
                  worldTransform: bodyTransform,
                  halfExtents: halfExtents,
                  friction: profile.friction,
                  restitution: profile.restitution,
                  mass: profile.mass,
                  continuous: profile.continuous,
                );
              case ColliderShape.sphere:
                physics.addDynamicSphere(
                  id: dynamicBodyId,
                  worldTransform: bodyTransform,
                  radius: profile.radius * radialScale,
                  friction: profile.friction,
                  restitution: profile.restitution,
                  mass: profile.mass,
                  continuous: profile.continuous,
                );
              case ColliderShape.capsule:
                physics.addDynamicCapsule(
                  id: dynamicBodyId,
                  worldTransform: bodyTransform,
                  radius: profile.radius * radialScale,
                  halfHeight: profile.halfHeight * physicsScale.y,
                  friction: profile.friction,
                  restitution: profile.restitution,
                  mass: profile.mass,
                  continuous: profile.continuous,
                );
              case ColliderShape.convexHull:
                physics.addDynamicConvexHull(
                  id: dynamicBodyId,
                  worldTransform: bodyTransform,
                  vertices: hullVertices,
                  friction: profile.friction,
                  restitution: profile.restitution,
                  mass: profile.mass,
                  continuous: profile.continuous,
                );
              case ColliderShape.triangleMesh:
              case ColliderShape.none:
                break;
            }
          }
        }
      }

      if (!mounted) return;
      setState(() {
        _placed.add(
          _PlacedAsset(
            anchor: anchor,
            node: node,
            anchorWorldTransform: anchorTransform,
            bodyId: dynamicBodyId ?? '',
            floorBodyId: floorBodyId ?? '',
            identity: identity,
          ),
        );
        _status = physics == null
            ? 'تم تثبيت ${identity.displayName} · محرك الفيزياء غير متاح.'
            : dynamicBodyId == null
                ? identity.physics.collider == ColliderShape.none
                    ? 'تم تثبيت ${identity.displayName} · دون مصادم فيزيائي.'
                    : 'تم تثبيت ${identity.displayName} · يحتاج مصادم المثلثات إلى هندسة Mesh مطبوخة.'
                : identity.physics.isStatic
                    ? 'تم تثبيت ${identity.displayName} · مصادم Jolt ثابت.'
                    : 'تم تثبيت ${identity.displayName} · تصادم وجاذبية Jolt مفعّلان.';
      });
    } catch (error) {
      if (dynamicBodyId != null) _physics?.removeBody(dynamicBodyId);
      if (floorBodyId != null) _physics?.removeBody(floorBodyId);
      if (createdNode != null) await objects.removeNode(createdNode);
      if (anchorWasAdded) await anchors.removeAnchor(anchor);
      if (mounted) setState(() => _status = 'فشلت عملية التثبيت: $error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _removeLast() async {
    if (_placed.isEmpty) return;
    final asset = _placed.removeLast();
    if (asset.bodyId.isNotEmpty) _physics?.removeBody(asset.bodyId);
    if (asset.floorBodyId.isNotEmpty) _physics?.removeBody(asset.floorBodyId);
    _manuallyControlledNodes.remove(asset.node.name);
    await _objects?.removeNode(asset.node);
    await _anchors?.removeAnchor(asset.anchor);
    if (mounted) {
      setState(
        () => _status = 'تمت إزالة آخر أصل رقمي. المتبقي: ${_placed.length}',
      );
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(LgWingDeckService.instance.hide());
    _stopPhysicsTicker();
    _handTrackingEnabled = false;
    final handPerception = _handPerception;
    final session = _session;
    _handPerception = null;
    _physics?.dispose();
    unawaited(() async {
      await handPerception?.dispose();
      await session?.dispose();
    }());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('الواقع المعزز'),
      actions: [
        Padding(
          padding: const EdgeInsetsDirectional.only(end: 16),
          child: Center(
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: AppColors.success.withValues(alpha: .10),
                borderRadius: BorderRadius.circular(30),
              ),
              child: const Row(
                children: [
                  Icon(Icons.circle, color: AppColors.success, size: 6),
                  SizedBox(width: 6),
                  Text(
                    'AR SESSION',
                    style: TextStyle(
                      color: AppColors.success,
                      fontSize: 8,
                      letterSpacing: .8,
                      fontWeight: FontWeight.w900,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    ),
    body: Stack(
      children: [
        ARView(
          showPlatformType: false,
          planeDetectionConfig: PlaneDetectionConfig.horizontalAndVertical,
          onARViewCreated: _onCreated,
        ),
        Positioned(
          top: 16,
          left: 14,
          right: 14,
          child: Container(
            padding: const EdgeInsets.all(13),
            decoration: BoxDecoration(
              color: const Color(0xE6101A28),
              borderRadius: BorderRadius.circular(18),
              border: Border.all(color: AppColors.border),
            ),
            child: Row(
              children: [
                const Icon(Icons.radar_rounded, color: AppColors.primary, size: 21),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    _status,
                    style: const TextStyle(
                      color: AppColors.text,
                      fontSize: 11,
                      height: 1.45,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        Positioned(
          left: 14,
          right: 14,
          bottom: 16,
          child: SafeArea(
            child: Container(
              padding: const EdgeInsets.all(13),
              decoration: BoxDecoration(
                color: const Color(0xEE101A28),
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: AppColors.primary.withValues(alpha: .25)),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      const Icon(
                        Icons.view_in_ar_rounded,
                        color: AppColors.primary,
                        size: 20,
                      ),
                      const SizedBox(width: 9),
                      const Expanded(
                        child: Text(
                          'الأصول المثبّتة',
                          style: TextStyle(fontWeight: FontWeight.w800),
                        ),
                      ),
                      Text(
                        _placed.length.toString().padLeft(2, '0'),
                        style: const TextStyle(
                          color: AppColors.primary,
                          fontSize: 17,
                          fontWeight: FontWeight.w900,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 11),
                  SizedBox(
                    width: double.infinity,
                    height: 48,
                    child: FilledButton.icon(
                      onPressed: _busy || _placed.isEmpty ? null : _removeLast,
                      icon: const Icon(Icons.delete_outline_rounded),
                      label: const Text('إزالة آخر مجسم'),
                    ),
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    'المجسمات رقمية ولا تغيّر الأجسام الحقيقية.',
                    style: TextStyle(color: AppColors.muted, fontSize: 10),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    ),
  );
}
, caseSensitive: false), '')),
        meshPath: widget.modelPath ?? _sampleModel,
        physics: const PhysicsProfile(
          mass: 1,
          collider: ColliderShape.box,
          halfExtents: [0.07, 0.06, 0.09],
          friction: 0.65,
          restitution: 0.08,
        ),
        tags: const ['duck', 'bird', 'sample', 'movable'],
        metadata: const {'assetKind': 'sample', 'format': 'glb'},
      );

      var physics = _physics;
      if (physics == null) {
        try {
          physics = PhysicsSceneService();
          _physics = physics;
          _startPhysicsTicker();
        } catch (error) {
          // A native physics failure must not roll back an otherwise successful
          // AR placement or take down the camera session.
          physics = null;
          if (mounted) {
            setState(() => _status = 'تم تثبيت المجسم · تعذرت تهيئة Jolt: $error');
          }
        }
      }
      if (physics != null && !physics.isDisposed) {
        floorBodyId = 'floor_${node.name}';
        dynamicBodyId = 'body_${node.name}';

        final planeNormal = Vector3(
          anchorTransform[4],
          anchorTransform[5],
          anchorTransform[6],
        );
        if (planeNormal.length2 > 1e-8) {
          planeNormal.normalize();
        } else {
          planeNormal.setValues(0, 1, 0);
        }

        final floorTransform = Matrix4.copy(anchorTransform)
          ..setTranslation(
            anchorTransform.getTranslation() - planeNormal * 0.025,
          );
        final bodyTransform = Matrix4.copy(anchorTransform)
          ..setTranslation(
            anchorTransform.getTranslation() + planeNormal * 0.16,
          );

        physics.addStaticBox(
          id: floorBodyId,
          worldTransform: floorTransform,
          halfExtents: Vector3(2, 0.025, 2),
          friction: 0.9,
        );
        physics.addDynamicBox(
          id: dynamicBodyId,
          worldTransform: bodyTransform,
          halfExtents: Vector3(
            identity.physics.halfExtents[0],
            identity.physics.halfExtents[1],
            identity.physics.halfExtents[2],
          ),
          friction: identity.physics.friction,
          restitution: identity.physics.restitution,
          mass: identity.physics.mass,
          continuous: identity.physics.continuous,
        );
      }

      if (!mounted) return;
      setState(() {
        _placed.add(
          _PlacedAsset(
            anchor: anchor,
            node: node,
            anchorWorldTransform: anchorTransform,
            bodyId: dynamicBodyId ?? '',
            floorBodyId: floorBodyId ?? '',
            identity: identity,
          ),
        );
        _status = physics == null
            ? 'تم تثبيت ${identity.displayName} · محرك الفيزياء غير متاح.'
            : 'تم تثبيت ${identity.displayName} · تصادم وجاذبية Jolt مفعّلان.';
      });
    } catch (error) {
      if (dynamicBodyId != null) _physics?.removeBody(dynamicBodyId);
      if (floorBodyId != null) _physics?.removeBody(floorBodyId);
      if (createdNode != null) await objects.removeNode(createdNode);
      if (anchorWasAdded) await anchors.removeAnchor(anchor);
      if (mounted) setState(() => _status = 'فشلت عملية التثبيت: $error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _removeLast() async {
    if (_placed.isEmpty) return;
    final asset = _placed.removeLast();
    _physics?.removeBody(asset.bodyId);
    _physics?.removeBody(asset.floorBodyId);
    _manuallyControlledNodes.remove(asset.node.name);
    await _objects?.removeNode(asset.node);
    await _anchors?.removeAnchor(asset.anchor);
    if (mounted) {
      setState(
        () => _status = 'تمت إزالة آخر أصل رقمي. المتبقي: ${_placed.length}',
      );
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(LgWingDeckService.instance.hide());
    _stopPhysicsTicker();
    _handTrackingEnabled = false;
    final handPerception = _handPerception;
    final session = _session;
    _handPerception = null;
    _physics?.dispose();
    unawaited(() async {
      await handPerception?.dispose();
      await session?.dispose();
    }());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('الواقع المعزز'),
      actions: [
        Padding(
          padding: const EdgeInsetsDirectional.only(end: 16),
          child: Center(
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: AppColors.success.withValues(alpha: .10),
                borderRadius: BorderRadius.circular(30),
              ),
              child: const Row(
                children: [
                  Icon(Icons.circle, color: AppColors.success, size: 6),
                  SizedBox(width: 6),
                  Text(
                    'AR SESSION',
                    style: TextStyle(
                      color: AppColors.success,
                      fontSize: 8,
                      letterSpacing: .8,
                      fontWeight: FontWeight.w900,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    ),
    body: Stack(
      children: [
        ARView(
          showPlatformType: false,
          planeDetectionConfig: PlaneDetectionConfig.horizontalAndVertical,
          onARViewCreated: _onCreated,
        ),
        Positioned(
          top: 16,
          left: 14,
          right: 14,
          child: Container(
            padding: const EdgeInsets.all(13),
            decoration: BoxDecoration(
              color: const Color(0xE6101A28),
              borderRadius: BorderRadius.circular(18),
              border: Border.all(color: AppColors.border),
            ),
            child: Row(
              children: [
                const Icon(Icons.radar_rounded, color: AppColors.primary, size: 21),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    _status,
                    style: const TextStyle(
                      color: AppColors.text,
                      fontSize: 11,
                      height: 1.45,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        Positioned(
          left: 14,
          right: 14,
          bottom: 16,
          child: SafeArea(
            child: Container(
              padding: const EdgeInsets.all(13),
              decoration: BoxDecoration(
                color: const Color(0xEE101A28),
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: AppColors.primary.withValues(alpha: .25)),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      const Icon(
                        Icons.view_in_ar_rounded,
                        color: AppColors.primary,
                        size: 20,
                      ),
                      const SizedBox(width: 9),
                      const Expanded(
                        child: Text(
                          'الأصول المثبّتة',
                          style: TextStyle(fontWeight: FontWeight.w800),
                        ),
                      ),
                      Text(
                        _placed.length.toString().padLeft(2, '0'),
                        style: const TextStyle(
                          color: AppColors.primary,
                          fontSize: 17,
                          fontWeight: FontWeight.w900,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 11),
                  SizedBox(
                    width: double.infinity,
                    height: 48,
                    child: FilledButton.icon(
                      onPressed: _busy || _placed.isEmpty ? null : _removeLast,
                      icon: const Icon(Icons.delete_outline_rounded),
                      label: const Text('إزالة آخر مجسم'),
                    ),
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    'المجسمات رقمية ولا تغيّر الأجسام الحقيقية.',
                    style: TextStyle(color: AppColors.muted, fontSize: 10),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    ),
  );
}
