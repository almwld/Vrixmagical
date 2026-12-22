import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../domain/vrix_object.dart';

class CatalogAsset {
  const CatalogAsset({
    required this.object,
    required this.category,
    required this.license,
    required this.sourceName,
    this.attribution,
  });

  final VrixObject object;
  final String category;
  final String license;
  final String sourceName;
  final String? attribution;

  factory CatalogAsset.fromJson(Map<String, dynamic> json) {
    final asset = CatalogAsset(
      object: VrixObject.fromJson(
        Map<String, dynamic>.from(json['object'] as Map),
      ),
      category: json['category'] as String,
      license: json['license'] as String,
      sourceName: json['sourceName'] as String,
      attribution: json['attribution'] as String?,
    );
    asset.validate();
    return asset;
  }

  Map<String, dynamic> toJson() => {
        'category': category,
        'license': license,
        'sourceName': sourceName,
        if (attribution != null) 'attribution': attribution,
        'object': object.toJson(),
      };

  void validate() {
    if (category.trim().isEmpty || sourceName.trim().isEmpty ||
        license.trim().isEmpty) {
      throw const FormatException(
        'Catalog entries require category, source and license metadata.',
      );
    }
    final path = object.meshPath;
    if (path.contains(String.fromCharCode(92)) ||
    if (path.startsWith('/') ||
        path.split('/').any((segment) => segment == '..') ||
        !RegExp(r'\.(glb|gltf)$', caseSensitive: false).hasMatch(path)) {
      throw const FormatException(
        'Catalog meshPath must be a safe relative GLB/GLTF path.',
      );
    }
  }
}

/// Loads a versioned, license-aware catalog. It intentionally does not invent
/// or bundle third-party model files: each entry is accepted only when its
/// referenced asset is actually present in the packaged application.
class ObjectLibraryCatalog {
  ObjectLibraryCatalog._(this.assets);

  final List<CatalogAsset> assets;

  static Future<ObjectLibraryCatalog> load({
    AssetBundle? bundle,
    String manifestPath = 'assets/models/manifest.json',
  }) async {
    final raw = await (bundle ?? rootBundle).loadString(manifestPath);
    return ObjectLibraryCatalog.decode(raw);
  }

  factory ObjectLibraryCatalog.decode(String raw) {
    final root = jsonDecode(raw) as Map<String, dynamic>;
    if (root['schemaVersion'] != 1) {
      throw const FormatException('Unsupported object catalog schema version.');
    }
    final entries = (root['assets'] as List? ?? const [])
        .map((entry) => CatalogAsset.fromJson(
              Map<String, dynamic>.from(entry as Map),
            ))
        .toList(growable: false);
    final ids = <String>{};
    for (final entry in entries) {
      if (!ids.add(entry.object.id)) {
        throw FormatException('Duplicate catalog object id: ${entry.object.id}');
      }
    }
    return ObjectLibraryCatalog._(List.unmodifiable(entries));
  }

  Map<String, dynamic> toJson() => {
        'schemaVersion': 1,
        'assets': assets.map((asset) => asset.toJson()).toList(),
      };

  List<CatalogAsset> search({
    String? query,
    String? category,
  }) {
    final needle = query?.trim().toLowerCase() ?? '';
    final selectedCategory = category?.trim().toLowerCase();
    return assets.where((asset) {
      if (selectedCategory != null && selectedCategory.isNotEmpty &&
          asset.category.toLowerCase() != selectedCategory) {
        return false;
      }
      if (needle.isEmpty) return true;
      return asset.object.displayName.toLowerCase().contains(needle) ||
          asset.object.tags.any((tag) => tag.toLowerCase().contains(needle));
    }).toList(growable: false);
  }
}


/// Persistent local catalog for user-imported GLB/GLTF files.
class ObjectLibraryStore {
  ObjectLibraryStore._(this.rootDirectory, this._catalog, this._manifestFile);

  final Directory rootDirectory;
  ObjectLibraryCatalog _catalog;
  final File _manifestFile;

  ObjectLibraryCatalog get catalog => _catalog;

  static Future<ObjectLibraryStore> open({
    Directory? supportDirectory,
    AssetBundle? bundle,
    String manifestPath = 'assets/models/manifest.json',
  }) async {
    final root = supportDirectory ?? await getApplicationSupportDirectory();
    await root.create(recursive: true);
    final file = File('${root.path}/object_library.json');
    final raw = await file.exists()
        ? await file.readAsString()
        : await (bundle ?? rootBundle).loadString(manifestPath);
    return ObjectLibraryStore._(root, ObjectLibraryCatalog.decode(raw), file);
  }

  Future<CatalogAsset> importModel(String sourcePath) async {
    final source = File(sourcePath);
    if (!await source.exists()) {
      throw const FileSystemException('Selected 3D model does not exist.');
    }
    final extension = source.path.split('.').last.toLowerCase();
    if (extension != 'glb' && extension != 'gltf') {
      throw const FormatException('Only GLB and GLTF models can be imported.');
    }

    final originalName = source.uri.pathSegments.isEmpty
        ? 'model.$extension'
        : source.uri.pathSegments.last;
    final stem = originalName.replaceFirst(
      RegExp(r'\.(glb|gltf)$', caseSensitive: false),
      '',
    );
    final safeStem = stem.toLowerCase().replaceAll(RegExp(r'[^a-z0-9_-]+'), '-');
    final timestamp = DateTime.now().microsecondsSinceEpoch;
    final folderName = '${timestamp}_${safeStem.isEmpty ? 'model' : safeStem}';
    final relativeDirectory = 'models/imported/$folderName';
    final destinationDirectory = Directory(
      '${rootDirectory.path}/$relativeDirectory',
    );
    await destinationDirectory.create(recursive: true);

    final destination = File('${destinationDirectory.path}/$originalName');
    var dependencyCount = 0;
    try {
      if (extension == 'gltf') {
        final document = jsonDecode(await source.readAsString());
        if (document is! Map<String, dynamic>) {
          throw const FormatException('GLTF document root must be a JSON object.');
        }
        final dependencies = <String>{};
        for (final section in ['buffers', 'images']) {
          final entries = document[section];
          if (entries == null) continue;
          if (entries is! List) {
            throw FormatException('GLTF $section must be an array.');
          }
          for (final entry in entries) {
            if (entry is! Map || entry['uri'] == null) continue;
            final rawUri = entry['uri'];
            if (rawUri is! String || rawUri.isEmpty) {
              throw FormatException('GLTF $section contains an invalid URI.');
            }
            if (rawUri.startsWith('data:')) continue;
            if (rawUri.contains(String.fromCharCode(92))) {
              throw const FormatException('GLTF dependency paths must use relative URI separators.');
            }
            final uri = Uri.parse(rawUri);
            final segments = uri.pathSegments;
            if (uri.hasScheme ||
                uri.hasAuthority ||
                uri.hasQuery ||
                uri.hasFragment ||
                uri.path.startsWith('/') ||
                segments.isEmpty ||
                segments.any((part) =>
                    part.isEmpty ||
                    part == '..' ||
                    part.contains('/') ||
                    part.contains(String.fromCharCode(92)) ||
                    part.contains('\u0000'))) {
              throw FormatException('Unsafe or unsupported GLTF dependency URI: $rawUri');
            }
            final normalizedSegments =
                segments.where((part) => part != '.').toList(growable: false);
            if (normalizedSegments.isEmpty) {
              throw FormatException('GLTF dependency URI has no file path: $rawUri');
            }
            dependencies.add(normalizedSegments.join(Platform.pathSeparator));
          }
        }
        dependencyCount = dependencies.length;
        for (final relativeDependency in dependencies) {
          final dependency = File(
            '${source.parent.path}/$relativeDependency',
          );
          if (!await dependency.exists()) {
            throw FileSystemException(
              'GLTF dependency is missing: $relativeDependency',
              dependency.path,
            );
          }
          final copied = File(
            '${destinationDirectory.path}/$relativeDependency',
          );
          await copied.parent.create(recursive: true);
          await dependency.copy(copied.path);
        }
      }
      await source.copy(destination.path);

      final tags = safeStem
          .split(RegExp(r'[-_]+'))
          .where((tag) => tag.isNotEmpty)
          .toSet()
          .toList();
      final object = VrixObject(
        id: 'import-$timestamp',
        source: ObjectSource.imported,
        displayName: stem.isEmpty ? 'Imported model' : stem,
        meshPath: '$relativeDirectory/$originalName',
        physics: const PhysicsProfile(),
        transform: const VrixTransform(
          position: [0, 0.16, 0],
          scale: [0.12, 0.12, 0.12],
        ),
        tags: tags.isEmpty ? const ['imported', '3d-model'] : tags,
        metadata: <String, Object>{
          'userProvided': true,
          'format': extension,
          'dependencyCount': dependencyCount,
        },
      );
      final asset = CatalogAsset(
        object: object,
        category: 'imported',
        license: 'User-provided',
        sourceName: 'Local import',
      );
      asset.validate();
      final previousCatalog = _catalog;
      _catalog = ObjectLibraryCatalog._(
        List.unmodifiable([..._catalog.assets, asset]),
      );
      try {
        await _save();
      } catch (_) {
        _catalog = previousCatalog;
        rethrow;
      }
      return asset;
    } catch (_) {
      try {
        if (await destinationDirectory.exists()) {
          await destinationDirectory.delete(recursive: true);
        }
      } on FileSystemException {
        // Best-effort cleanup; no catalog entry is committed on failure.
      }
      rethrow;
    }
  }

  /// Removes a user-imported asset from the catalog and then deletes its
  /// private copied file. Packaged/library assets are intentionally protected.
  Future<void> deleteImportedModel(String objectId) async {
    final index = _catalog.assets.indexWhere((asset) => asset.object.id == objectId);
    if (index < 0) throw StateError('Unknown library asset: $objectId');
    final asset = _catalog.assets[index];
    if (asset.object.source != ObjectSource.imported) {
      throw StateError('Only user-imported models can be deleted.');
    }
    final relative = asset.object.meshPath;
    final segments = relative.split('/');
    if (relative.contains(String.fromCharCode(92)) ||
    if (relative.startsWith('/') ||
        segments.length < 3 ||
        segments.first != 'models' ||
        segments[1] != 'imported' ||
        segments.any((segment) => segment.isEmpty || segment == '.' || segment == '..')) {
      throw const FormatException('Imported model path is outside the managed library folder.');
    }

    final nextAssets = List<CatalogAsset>.of(_catalog.assets)..removeAt(index);
    final nextCatalog = ObjectLibraryCatalog._(List.unmodifiable(nextAssets));
    final previousCatalog = _catalog;
    _catalog = nextCatalog;
    try {
      await _save();
    } catch (_) {
      _catalog = previousCatalog;
      rethrow;
    }

    final file = File('${rootDirectory.path}/${segments.join('/')}');
    final importedDirectory = segments.length >= 4
        ? Directory('${rootDirectory.path}/${segments.take(3).join('/' )}')
        : null;
    try {
      if (importedDirectory != null && await importedDirectory.exists()) {
        await importedDirectory.delete(recursive: true);
      } else if (await file.exists()) {
        await file.delete();
      }
    } on FileSystemException {
      // Catalog removal is authoritative; a failed physical cleanup leaves
      // only orphaned private bytes and never a dangling visible entry.
    }
  }

  Future<void> _save() async {
    await _manifestFile.parent.create(recursive: true);
    final temporary = File('${_manifestFile.path}.tmp');
    try {
      await temporary.writeAsString(jsonEncode(_catalog.toJson()), flush: true);
      // On Android/Linux rename replaces the destination atomically. Do not
      // delete the previous manifest first: a failed rename must leave the
      // last committed catalog readable.
      await temporary.rename(_manifestFile.path);
    } catch (_) {
      try {
        if (await temporary.exists()) await temporary.delete();
      } on FileSystemException {
        // Best-effort cleanup only; the previous manifest remains authoritative.
      }
      rethrow;
    }
  }
}
, caseSensitive: false),
      '',
    );
    final safeStem = stem.toLowerCase().replaceAll(RegExp(r'[^a-z0-9_-]+'), '-');
    final timestamp = DateTime.now().microsecondsSinceEpoch;
    final folderName = '${timestamp}_${safeStem.isEmpty ? 'model' : safeStem}';
    final relativeDirectory = 'models/imported/$folderName';
    final destinationDirectory = Directory(
      '${rootDirectory.path}/$relativeDirectory',
    );
    await destinationDirectory.create(recursive: true);

    final destination = File('${destinationDirectory.path}/$originalName');
    var dependencyCount = 0;
    try {
      if (extension == 'gltf') {
        final document = jsonDecode(await source.readAsString());
        if (document is! Map<String, dynamic>) {
          throw const FormatException('GLTF document root must be a JSON object.');
        }
        final dependencies = <String>{};
        for (final section in ['buffers', 'images']) {
          final entries = document[section];
          if (entries == null) continue;
          if (entries is! List) {
            throw FormatException('GLTF $section must be an array.');
          }
          for (final entry in entries) {
            if (entry is! Map || entry['uri'] == null) continue;
            final rawUri = entry['uri'];
            if (rawUri is! String || rawUri.isEmpty) {
              throw FormatException('GLTF $section contains an invalid URI.');
            }
            if (rawUri.startsWith('data:')) continue;
            if (rawUri.contains(String.fromCharCode(92))) {
              throw const FormatException('GLTF dependency paths must use relative URI separators.');
            }
            final uri = Uri.parse(rawUri);
            final segments = uri.pathSegments;
            if (uri.hasScheme ||
                uri.hasAuthority ||
                uri.hasQuery ||
                uri.hasFragment ||
                uri.path.startsWith('/') ||
                segments.isEmpty ||
                segments.any((part) =>
                    part.isEmpty ||
                    part == '.' ||
                    part == '..' ||
                    part.contains('/') ||
                    part.contains(String.fromCharCode(92)) ||
                    part.contains('\u0000'))) {
              throw FormatException('Unsafe or unsupported GLTF dependency URI: $rawUri');
            }
            dependencies.add(segments.join(Platform.pathSeparator));
          }
        }
        dependencyCount = dependencies.length;
        for (final relativeDependency in dependencies) {
          final dependency = File(
            '${source.parent.path}/$relativeDependency',
          );
          if (!await dependency.exists()) {
            throw FileSystemException(
              'GLTF dependency is missing: $relativeDependency',
              dependency.path,
            );
          }
          final copied = File(
            '${destinationDirectory.path}/$relativeDependency',
          );
          await copied.parent.create(recursive: true);
          await dependency.copy(copied.path);
        }
      }
      await source.copy(destination.path);

      final tags = safeStem
          .split(RegExp(r'[-_]+'))
          .where((tag) => tag.isNotEmpty)
          .toSet()
          .toList();
      final object = VrixObject(
        id: 'import-$timestamp',
        source: ObjectSource.imported,
        displayName: stem.isEmpty ? 'Imported model' : stem,
        meshPath: '$relativeDirectory/$originalName',
        physics: const PhysicsProfile(),
        transform: const VrixTransform(
          position: [0, 0.16, 0],
          scale: [0.12, 0.12, 0.12],
        ),
        tags: tags.isEmpty ? const ['imported', '3d-model'] : tags,
        metadata: <String, Object>{
          'userProvided': true,
          'format': extension,
          'dependencyCount': dependencyCount,
        },
      );
      final asset = CatalogAsset(
        object: object,
        category: 'imported',
        license: 'User-provided',
        sourceName: 'Local import',
      );
      asset.validate();
      final previousCatalog = _catalog;
      _catalog = ObjectLibraryCatalog._(
        List.unmodifiable([..._catalog.assets, asset]),
      );
      try {
        await _save();
      } catch (_) {
        _catalog = previousCatalog;
        rethrow;
      }
      return asset;
    } catch (_) {
      try {
        if (await destinationDirectory.exists()) {
          await destinationDirectory.delete(recursive: true);
        }
      } on FileSystemException {
        // Best-effort cleanup; no catalog entry is committed on failure.
      }
      rethrow;
    }
  }

  /// Removes a user-imported asset from the catalog and then deletes its
  /// private copied file. Packaged/library assets are intentionally protected.
  Future<void> deleteImportedModel(String objectId) async {
    final index = _catalog.assets.indexWhere((asset) => asset.object.id == objectId);
    if (index < 0) throw StateError('Unknown library asset: $objectId');
    final asset = _catalog.assets[index];
    if (asset.object.source != ObjectSource.imported) {
      throw StateError('Only user-imported models can be deleted.');
    }
    final relative = asset.object.meshPath.replaceAll('\\\\', '/');
    final segments = relative.split('/');
    if (relative.startsWith('/') ||
        segments.length < 3 ||
        segments.first != 'models' ||
        segments[1] != 'imported' ||
        segments.any((segment) => segment.isEmpty || segment == '.' || segment == '..')) {
      throw const FormatException('Imported model path is outside the managed library folder.');
    }

    final nextAssets = List<CatalogAsset>.of(_catalog.assets)..removeAt(index);
    final nextCatalog = ObjectLibraryCatalog._(List.unmodifiable(nextAssets));
    final previousCatalog = _catalog;
    _catalog = nextCatalog;
    try {
      await _save();
    } catch (_) {
      _catalog = previousCatalog;
      rethrow;
    }

    final file = File('${rootDirectory.path}/${segments.join('/')}');
    final importedDirectory = segments.length >= 4
        ? Directory('${rootDirectory.path}/${segments.take(3).join('/' )}')
        : null;
    try {
      if (importedDirectory != null && await importedDirectory.exists()) {
        await importedDirectory.delete(recursive: true);
      } else if (await file.exists()) {
        await file.delete();
      }
    } on FileSystemException {
      // Catalog removal is authoritative; a failed physical cleanup leaves
      // only orphaned private bytes and never a dangling visible entry.
    }
  }

  Future<void> _save() async {
    await _manifestFile.parent.create(recursive: true);
    final temporary = File('${_manifestFile.path}.tmp');
    try {
      await temporary.writeAsString(jsonEncode(_catalog.toJson()), flush: true);
      // On Android/Linux rename replaces the destination atomically. Do not
      // delete the previous manifest first: a failed rename must leave the
      // last committed catalog readable.
      await temporary.rename(_manifestFile.path);
    } catch (_) {
      try {
        if (await temporary.exists()) await temporary.delete();
      } on FileSystemException {
        // Best-effort cleanup only; the previous manifest remains authoritative.
      }
      rethrow;
    }
  }
}
