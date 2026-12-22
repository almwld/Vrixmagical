import 'package:flutter_test/flutter_test.dart';
import 'package:virxmagical/domain/soft_body_contact_policy.dart';

void main() {
  group('SoftBodyContactPolicy', () {
    test('accepts the first contact and repeated events from its owner', () {
      expect(
        SoftBodyContactPolicy.shouldAcceptContact(
          currentBodyId: null,
          incomingBodyId: 'rigid-a',
        ),
        isTrue,
      );
      expect(
        SoftBodyContactPolicy.shouldAcceptContact(
          currentBodyId: 'rigid-a',
          incomingBodyId: 'rigid-a',
        ),
        isTrue,
      );
    });

    test('selects one owner deterministically independent of event order', () {
      expect(
        SoftBodyContactPolicy.shouldAcceptContact(
          currentBodyId: 'rigid-b',
          incomingBodyId: 'rigid-a',
        ),
        isTrue,
      );
      expect(
        SoftBodyContactPolicy.shouldAcceptContact(
          currentBodyId: 'rigid-a',
          incomingBodyId: 'rigid-b',
        ),
        isFalse,
      );
    });

    test('selects up to four distinct contact slots deterministically', () {
      final forward = SoftBodyContactPolicy.selectContactOwners(
        ['rigid-d', 'rigid-b', 'rigid-a', 'rigid-c', 'rigid-e', 'rigid-a', ''],
      );
      final reverse = SoftBodyContactPolicy.selectContactOwners(
        ['rigid-e', '', 'rigid-a', 'rigid-c', 'rigid-b', 'rigid-d'],
      );
      expect(forward, <String>['rigid-a', 'rigid-b', 'rigid-c', 'rigid-d']);
      expect(reverse, forward);
      expect(
        SoftBodyContactPolicy.selectContactOwners(
          ['rigid-a', 'rigid-b'],
          maximumContacts: 1,
        ),
        <String>['rigid-a'],
      );
      expect(
        () => SoftBodyContactPolicy.selectContactOwners(const [], maximumContacts: 0),
        throwsArgumentError,
      );
    });

    test('rejects empty incoming IDs', () {
      expect(
        SoftBodyContactPolicy.shouldAcceptContact(
          currentBodyId: null,
          incomingBodyId: '',
        ),
        isFalse,
      );
    });
  });
}
