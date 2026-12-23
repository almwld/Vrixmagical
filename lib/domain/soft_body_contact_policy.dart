/// Deterministic ownership policy for XPBD's bounded per-vertex contact slots.
///
/// Jolt overlap hits are sorted by stable body ID before this policy is applied.
/// Each XPBD vertex can therefore retain up to [maxContactsPerVertex] distinct
/// rigid-body contacts without depending on native event arrival order.
class SoftBodyContactPolicy {
  const SoftBodyContactPolicy._();

  static const int maxContactsPerVertex = 4;

  /// Returns unique, non-empty body IDs in stable order, bounded by the
  /// available native XPBD contact slots.
  static List<String> selectContactOwners(
    Iterable<String> incomingBodyIds, {
    int maximumContacts = maxContactsPerVertex,
  }) {
    if (maximumContacts < 1) {
      throw ArgumentError.value(maximumContacts, 'maximumContacts');
    }
    final ids = incomingBodyIds
        .where((id) => id.isNotEmpty)
        .toSet()
        .toList()
      ..sort();
    return List<String>.unmodifiable(ids.take(maximumContacts));
  }

  /// Compatibility helper for callers that still model a single contact slot.
  static bool shouldAcceptContact({
    required String? currentBodyId,
    required String incomingBodyId,
  }) {
    if (incomingBodyId.isEmpty) return false;
    if (currentBodyId == null || currentBodyId == incomingBodyId) return true;
    return incomingBodyId.compareTo(currentBodyId) < 0;
  }
}
