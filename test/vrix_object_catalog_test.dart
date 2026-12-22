import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:virxmagical/domain/vrix_object.dart';
import 'package:virxmagical/services/object_library_catalog.dart';

void main() {
  group('VrixObject identity', () {
    VrixObject sample() => VrixObject(
          id: 'chair-01',
          source: ObjectSource.library,
          displayName: 'Chair',
          meshPath: 'models/chair.glb',
          physics: const PhysicsProfile(
            mass: 5,
            collider: ColliderShape.box,
            halfExtents: [0.25, 0.45, 0.25],
          ),
          tags: const ['chair', 'furniture', 'movable'],
          metadata: const {'license': 'CC0', 'source': 'curated-library'},
        );

    test('round-trips every identity field through JSON', () {
      final original = sample();
      final restored = VrixObject.decode(original.encode());

      expect(restored.id, original.id);
      expect(restored.source, ObjectSource.library);
      expect(restored.physics.mass, 5);
      expect(restored.physics.collider, ColliderShape.box);
      expect(restored.tags, contains('furniture'));
      expect(restored.transform.position, [0, 0, 0]);
      expect(restored.metadata['license'], 'CC0');
    });

    test('semantic tags are case-insensitive and exact', () {
      final object = sample();
      expect(object.matchesTag('CHAIR'), isTrue);
      expect(object.matchesTag('furn'), isFalse);
      expect(object.matchesTag('  '), isFalse);
    });

    test('rejects invalid identity, transform and physical ranges', () {
      expect(
        () => VrixObject(
          id: '',
          source: ObjectSource.captured,
          displayName: 'Desk',
          meshPath: 'desk.glb',
          physics: const PhysicsProfile(),
          tags: const [],
        ),
        throwsFormatException,
      );
      expect(
        () => VrixTransform(scale: const [1, 0, 1]).validate(),
        throwsFormatException,
      );
      expect(
        () => PhysicsProfile(friction: 1.2).validate(),
        throwsFormatException,
      );
    });

    test('refuses credential-like metadata keys', () {
      expect(
        () => VrixObject(
          id: 'generated-1',
          source: ObjectSource.generated,
          displayName: 'Generated object',
          meshPath: 'generated.glb',
          physics: const PhysicsProfile(),
          tags: const ['generated'],
          metadata: const {'api_key': 'must-not-be-stored'},
        ),
        throwsFormatException,
      );
    });
  });

  group('ObjectLibraryCatalog', () {
    const manifest = '''
    {
      "schemaVersion": 1,
      "assets": [
        {
          "category": "furniture",
          "license": "CC0",
          "sourceName": "Quaternius",
          "object": {
            "schemaVersion": 1,
            "id": "chair-01",
            "source": "library",
            "displayName": "Chair",
            "meshPath": "models/chair.glb",
            "physics": {"mass": 5, "collider": "box"},
            "tags": ["chair", "furniture"],
            "transform": {},
            "metadata": {}
          }
        }
      ]
    }
    ''';

    test('parses, filters and searches a license-aware catalog', () {
      final catalog = ObjectLibraryCatalog.decode(manifest);
      expect(catalog.assets, hasLength(1));
      expect(catalog.search(category: 'FURNITURE'), hasLength(1));
      expect(catalog.search(query: 'chair').single.license, 'CC0');
      expect(catalog.search(query: 'vehicle'), isEmpty);
    });

    test('rejects duplicate ids, unsafe paths and unknown schema versions', () {
      expect(() => ObjectLibraryCatalog.decode('{"schemaVersion":2}'),
          throwsFormatException);
      final unsafe = manifest.replaceFirst('models/chair.glb', '../chair.glb');
      expect(() => ObjectLibraryCatalog.decode(unsafe), throwsFormatException);
      final duplicatePayload = manifest.replaceFirst(
        '"assets": [',
        '"assets": [',
      ).replaceFirst(
        '        }\n      ]',
        '        },\n        {\n          "category":"furniture",\n          "license":"CC0",\n          "sourceName":"Kenney",\n          "object": {"id":"chair-01","source":"library","displayName":"Chair 2","meshPath":"models/chair2.glb","physics":{},"tags":[],"transform":{},"metadata":{}}\n        }\n      ]',
      );
      expect(() => ObjectLibraryCatalog.decode(duplicatePayload),
          throwsFormatException);
    });
  });

  group('ObjectLibraryStore', () {
    test('imports GLB files into persistent storage and reloads the manifest',
        () async {
      final root = await Directory.systemTemp.createTemp('vrix-library-');
      try {
        await File('${root.path}/object_library.json').writeAsString(
          '{"schemaVersion":1,"assets":[]}',
        );
        final source = File('${root.path}/table.glb');
        await source.writeAsBytes([0x67, 0x6c, 0x54, 0x46]);

        final store = await ObjectLibraryStore.open(supportDirectory: root);
        final imported = await store.importModel(source.path);
        expect(imported.object.source, ObjectSource.imported);
        expect(imported.object.meshPath, startsWith('models/imported/'));
        expect(
          await File('${root.path}/${imported.object.meshPath}').exists(),
          isTrue,
        );

        final restored = await ObjectLibraryStore.open(supportDirectory: root);
        expect(restored.catalog.assets, hasLength(1));
        expect(restored.catalog.assets.single.object.id, imported.object.id);
      } finally {
        await root.delete(recursive: true);
      }
    });

    test('rolls back failed import without replacing the committed manifest', () async {
      final root = await Directory.systemTemp.createTemp('vrix-library-rollback-');
      try {
        final manifest = File('${root.path}/object_library.json');
        await manifest.writeAsString('{"schemaVersion":1,"assets":[]}');
        final temporaryPath = '${manifest.path}.tmp';
        await Directory(temporaryPath).create();
        final source = File('${root.path}/table.glb');
        await source.writeAsBytes([0x67, 0x6c, 0x54, 0x46]);

        final store = await ObjectLibraryStore.open(supportDirectory: root);
        await expectLater(
          store.importModel(source.path),
          throwsA(isA<FileSystemException>()),
        );
        expect(store.catalog.assets, isEmpty);
        expect(
          ObjectLibraryCatalog.decode(await manifest.readAsString()).assets,
          isEmpty,
        );
        final importedDirectory = Directory('${root.path}/models/imported');
        expect(await importedDirectory.exists(), isFalse);
      } finally {
        await root.delete(recursive: true);
      }
    });

    test('imports GLTF with relative buffers and textures and removes its folder', () async {
      final root = await Directory.systemTemp.createTemp('vrix-library-gltf-');
      try {
        await File('${root.path}/object_library.json').writeAsString(
          '{"schemaVersion":1,"assets":[]}',
        );
        final sourceDirectory = Directory('${root.path}/source');
        await Directory('${sourceDirectory.path}/textures').create(recursive: true);
        final source = File('${sourceDirectory.path}/scene.gltf');
        await source.writeAsString('''
{
  "asset": {"version": "2.0"},
  "buffers": [{"uri": "scene.bin", "byteLength": 4}],
  "images": [{"uri": "textures/albedo.png"}]
}
''');
        await File('${sourceDirectory.path}/scene.bin').writeAsBytes([1, 2, 3, 4]);
        await File('${sourceDirectory.path}/textures/albedo.png').writeAsBytes([5, 6, 7]);

        final store = await ObjectLibraryStore.open(supportDirectory: root);
        final imported = await store.importModel(source.path);
        final modelFile = File('${root.path}/${imported.object.meshPath}');
        final modelDirectory = modelFile.parent;
        expect(await modelFile.exists(), isTrue);
        expect(await File('${modelDirectory.path}/scene.bin').exists(), isTrue);
        expect(
          await File('${modelDirectory.path}/textures/albedo.png').exists(),
          isTrue,
        );
        expect(imported.object.metadata['format'], 'gltf');
        expect(imported.object.metadata['dependencyCount'], 2);

        await store.deleteImportedModel(imported.object.id);
        expect(await modelDirectory.exists(), isFalse);
        expect(store.catalog.assets, isEmpty);
      } finally {
        await root.delete(recursive: true);
      }
    });

    test('rejects GLTF dependency traversal without committing an asset', () async {
      final root = await Directory.systemTemp.createTemp('vrix-library-gltf-unsafe-');
      try {
        await File('${root.path}/object_library.json').writeAsString(
          '{"schemaVersion":1,"assets":[]}',
        );
        final source = File('${root.path}/unsafe.gltf');
        await source.writeAsString('''
{
  "asset": {"version": "2.0"},
  "buffers": [{"uri": "../outside.bin", "byteLength": 4}]
}
''');
        final store = await ObjectLibraryStore.open(supportDirectory: root);
        await expectLater(store.importModel(source.path), throwsFormatException);
        expect(store.catalog.assets, isEmpty);
      } finally {
        await root.delete(recursive: true);
      }
    });

    test('rejects unsupported import extensions', () async {
      final root = await Directory.systemTemp.createTemp('vrix-library-invalid-');
      try {
        await File('${root.path}/object_library.json').writeAsString(
          '{"schemaVersion":1,"assets":[]}',
        );
        final source = File('${root.path}/image.png');
        await source.writeAsBytes([1, 2, 3]);
        final store = await ObjectLibraryStore.open(supportDirectory: root);
        await expectLater(
          store.importModel(source.path),
          throwsFormatException,
        );
      } finally {
        await root.delete(recursive: true);
      }
    });
  });

}
