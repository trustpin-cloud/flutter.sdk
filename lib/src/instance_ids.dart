// The instance id of each Dart `TrustPin` object, for the transport. Not
// exported: `lib/src` is private to the package.

import '../trustpin_sdk.dart';

/// `null` for the shared (default) instance.
final Expando<String> _ids = Expando('trustpin.instanceId');

void registerInstanceId(TrustPin instance, String? id) {
  if (id != null) _ids[instance] = id;
}

String? instanceIdOf(TrustPin instance) => _ids[instance];
