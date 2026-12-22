import 'package:flutter_test/flutter_test.dart';
import 'package:virxmagical/services/research_runtime.dart';

void main() {
  group('shared scene interaction', () {
    test('two-hand transform rejects coincident points and computes midpoint', () {
      expect(TwoHandTransform.fromPoints(const Vec3.zero(), const Vec3.zero()), isNull);
      final transform = TwoHandTransform.fromPoints(const Vec3(0, 0, 0), const Vec3(2, 0, 0))!;
      expect(transform.midpoint.x, 1);
      expect(transform.distance, 2);
      expect(transform.applyScale(const Vec3.one(), 1).x, 2);
    });

    test('frame gate rejects overlap and recovers stale requests safely', () {
      final gate = FrameRequestGate(timeout: const Duration(seconds: 1));
      final start = DateTime.utc(2026, 1, 1);
      final generation = gate.tryStart(start)!;
      expect(gate.tryStart(start), isNull);
      expect(gate.recoverIfStale(start.add(const Duration(seconds: 2))), isTrue);
      expect(gate.complete(generation), isFalse);
      expect(gate.tryStart(start.add(const Duration(seconds: 2))), isNotNull);
    });

    test('performance governor degrades only after sustained slow frames', () {
      final governor = AdaptivePerformanceGovernor();
      for (var i = 0; i < 11; i++) {
        governor.recordFrame(const Duration(milliseconds: 60));
      }
      expect(governor.tier, PerformanceTier.balanced);
      governor.recordFrame(const Duration(milliseconds: 60));
      expect(governor.tier, PerformanceTier.low);
    });
  });

  group('fixed step physics', () {
    test('uses bounded fixed steps and applies gravity and impulses', () {
      final physics = FixedStepPhysics();
      physics.addBody(PhysicsBody(objectId: 'cube', position: const Vec3.zero()));
      physics.applyImpulse('cube', const Vec3(1, 0, 0));
      expect(physics.advance(1 / 30), 2);
      final body = physics.bodies.single;
      expect(body.position.x, closeTo(1 / 30, 1e-6));
      expect(body.position.y, lessThan(0));
      expect(physics.advance(1), 5);
    });

    test('rejects non-finite body state, impulses and out-of-range friction', () {
      final physics = FixedStepPhysics();
      expect(
        () => physics.addBody(PhysicsBody(
          objectId: 'nan-position',
          position: const Vec3(double.nan, 0, 0),
        )),
        throwsArgumentError,
      );
      expect(
        () => physics.addBody(PhysicsBody(
          objectId: 'infinite-velocity',
          position: const Vec3.zero(),
          velocity: const Vec3(double.infinity, 0, 0),
        )),
        throwsArgumentError,
      );
      physics.addBody(PhysicsBody(objectId: 'valid', position: const Vec3.zero()));
      expect(
        () => physics.applyImpulse('valid', const Vec3(0, double.nan, 0)),
        throwsArgumentError,
      );
      expect(
        () => physics.addCollider(const Collider(
          objectId: 'valid',
          halfExtents: Vec3.one(),
          friction: 1.01,
        )),
        throwsArgumentError,
      );
    });

    test('rejects non-finite gravity and invalid solver limits', () {
      final invalidGravity = FixedStepPhysics(
        gravity: const Vec3(double.nan, 0, 0),
      );
      invalidGravity.addBody(
        PhysicsBody(objectId: 'body', position: const Vec3.zero()),
      );
      expect(() => invalidGravity.advance(1 / 60), throwsStateError);

      final invalidStep = FixedStepPhysics(stepSeconds: 0);
      expect(() => invalidStep.advance(1 / 60), throwsStateError);
    });

    test('rejects invalid bodies and time deltas', () {
      final physics = FixedStepPhysics();
      expect(
        () => physics.addBody(PhysicsBody(objectId: '', position: const Vec3.zero())),
        throwsArgumentError,
      );
      expect(() => physics.advance(-1), throwsArgumentError);
    });
  });

  group('AABB collision solver', () {
    test('keeps a falling body above a static floor', () {
      final physics = FixedStepPhysics();
      physics.addBody(PhysicsBody(objectId: 'floor', position: const Vec3(0, -.5, 0)));
      physics.addCollider(const Collider(
        objectId: 'floor',
        halfExtents: Vec3(5, .5, 5),
        isStatic: true,
        restitution: 0,
      ));
      physics.addBody(PhysicsBody(objectId: 'box', position: const Vec3(0, 1, 0)));
      physics.addCollider(const Collider(
        objectId: 'box',
        halfExtents: Vec3(.5, .5, .5),
        restitution: 0,
      ));

      for (var i = 0; i < 180; i++) {
        physics.advance(1 / 60);
      }
      final box = physics.bodies.firstWhere((body) => body.objectId == 'box');
      expect(box.position.y, greaterThanOrEqualTo(.49));
      expect(box.velocity.y.abs(), lessThan(.05));
    });

    test('resolves a head-on collision between equal dynamic bodies', () {
      final physics = FixedStepPhysics(gravity: const Vec3.zero(), solverIterations: 2);
      // Start close enough that one fixed step produces actual AABB overlap.
      // The previous 1.2 m center separation could not collide in a 1/60 s
      // step at 1 m/s, so it tested free flight rather than collision response.
      physics.addBody(PhysicsBody(
        objectId: 'left',
        position: const Vec3(-.51, 0, 0),
        velocity: const Vec3(1, 0, 0),
      ));
      physics.addBody(PhysicsBody(
        objectId: 'right',
        position: const Vec3(.51, 0, 0),
        velocity: const Vec3(-1, 0, 0),
      ));
      physics.addCollider(const Collider(
        objectId: 'left',
        halfExtents: Vec3(.5, .5, .5),
        restitution: 1,
        friction: 0,
      ));
      physics.addCollider(const Collider(
        objectId: 'right',
        halfExtents: Vec3(.5, .5, .5),
        restitution: 1,
        friction: 0,
      ));

      physics.advance(1 / 60);
      final left = physics.bodies.firstWhere((body) => body.objectId == 'left');
      final right = physics.bodies.firstWhere((body) => body.objectId == 'right');
      expect(left.velocity.x, lessThan(0));
      expect(right.velocity.x, greaterThan(0));
    });

    test('rejects invalid or orphaned colliders and removes them with bodies', () {
      final physics = FixedStepPhysics();
      expect(
        () => physics.addCollider(const Collider(
          objectId: 'missing',
          halfExtents: Vec3.one(),
        )),
        throwsStateError,
      );
      physics.addBody(PhysicsBody(objectId: 'box', position: const Vec3.zero()));
      expect(
        () => physics.addCollider(const Collider(
          objectId: 'box',
          halfExtents: Vec3(0, 1, 1),
        )),
        throwsArgumentError,
      );
      physics.addCollider(const Collider(
        objectId: 'box',
        halfExtents: Vec3.one(),
      ));
      physics.removeBody('box');
      expect(physics.colliders, isEmpty);
    });
  });

  group('capture and constrained scene commands', () {
    test('capture manifest enforces pose shape and monotonic timestamps', () {
      final manifest = CaptureManifest(sessionId: 'session-1');
      final pose = List<double>.filled(16, 0)..[0] = 1;
      manifest.add(CaptureFrame(path: '/frame-1.jpg', timestampMicros: 10, cameraPose: pose));
      expect(
        () => manifest.add(CaptureFrame(path: '/frame-2.jpg', timestampMicros: 10, cameraPose: pose)),
        throwsStateError,
      );
      expect(manifest.frames, hasLength(1));
    });

    test('voice command parser allows only known object ids and safe verbs', () {
      final ids = {'lamp_1'};
      expect(SceneCommandParser.parse('hide lamp_1', ids)?.type, SceneCommandType.hide);
      expect(SceneCommandParser.parse('delete lamp_1', ids)?.requiresConfirmation, isTrue);
      expect(SceneCommandParser.parse('delete unknown', ids), isNull);
      expect(SceneCommandParser.parse('open settings', ids), isNull);
    });
  });

  test('scene registry enforces identity and consequential-action confirmation', () {
    final registry = SceneObjectRegistry();
    registry.register(const SceneObject(id: 'lamp_1', position: Vec3.zero()));
    expect(() => registry.register(const SceneObject(id: 'lamp_1', position: Vec3.zero())), throwsStateError);
    expect(registry.apply(const SceneCommand(type: SceneCommandType.hide, objectId: 'lamp_1')), isTrue);
    expect(registry['lamp_1']!.visible, isFalse);
    const delete = SceneCommand(type: SceneCommandType.delete, objectId: 'lamp_1', requiresConfirmation: true);
    expect(registry.apply(delete), isFalse);
    expect(registry['lamp_1'], isNotNull);
    expect(registry.apply(delete, confirmed: true), isTrue);
    expect(registry['lamp_1'], isNull);
  });

  test('capability report does not claim unimplemented native features', () {
    const capabilities = ResearchRuntimeCapabilities();
    expect(capabilities.edgeSam.state, RuntimeCapabilityState.fallback);
    expect(capabilities.depth.state, RuntimeCapabilityState.notProbed);
    expect(capabilities.reconstruction.state, RuntimeCapabilityState.unsupported);
    expect(capabilities.voice.state, RuntimeCapabilityState.unsupported);
  });
}
