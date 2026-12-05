import '../domain/model/http_client_kind.dart';

/// User intents the screen forwards to [MainViewModel.dispatch]. Keeping
/// these as a sealed hierarchy means new buttons add one case here and one
/// branch in the ViewModel, never a new public method on the ViewModel.
sealed class UiAction {
  const UiAction();
}

class ConfigureAction extends UiAction {
  final String organizationId;
  final String projectId;
  final String publicKey;

  const ConfigureAction({
    required this.organizationId,
    required this.projectId,
    required this.publicKey,
  });
}

class ConfigureFromBundleAction extends UiAction {
  const ConfigureFromBundleAction();
}

/// Choose the pinned client the test request is sent with.
class SelectClientAction extends UiAction {
  final HttpClientKind client;

  const SelectClientAction(this.client);
}

/// Send a GET to [url] through the selected pinned client.
class TestConnectionAction extends UiAction {
  final String url;

  const TestConnectionAction(this.url);
}

/// Check the host of [url] with `TrustPin.validateConnection`.
class ValidateHostAction extends UiAction {
  final String url;

  const ValidateHostAction(this.url);
}

class ClearLogAction extends UiAction {
  const ClearLogAction();
}

class ConsumeTransientMessageAction extends UiAction {
  const ConsumeTransientMessageAction();
}
