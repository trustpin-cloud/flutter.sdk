import 'data/repository/dio_network_repository.dart';
import 'data/repository/http_network_repository.dart';
import 'data/repository/trustpin_attest_repository.dart';
import 'data/repository/trustpin_configuration_repository.dart';
import 'data/repository/trustpin_verification_repository.dart';
import 'domain/model/http_client_kind.dart';
import 'domain/repository/attestation_repository.dart';
import 'domain/repository/configuration_repository.dart';
import 'domain/repository/logger.dart';
import 'domain/repository/verification_repository.dart';
import 'domain/usecase/attestation_use_cases.dart';
import 'domain/usecase/configure_pinning_from_bundle_use_case.dart';
import 'domain/usecase/configure_pinning_use_case.dart';
import 'domain/usecase/test_pinned_connection_use_case.dart';
import 'domain/usecase/validate_host_use_case.dart';

/// Process-wide singletons + use-case factories. Sample-grade DI — one place
/// to wire concrete repositories, one factory per use case so each invocation
/// can take a request-scoped [Logger]. A real app would replace this with
/// `get_it`, `injectable`, Riverpod, etc.
class ServiceLocator {
  final ConfigurationRepository configurationRepository =
      TrustPinConfigurationRepository();
  final HttpNetworkRepository httpNetworkRepository = HttpNetworkRepository();
  final DioNetworkRepository dioNetworkRepository = DioNetworkRepository();
  final VerificationRepository verificationRepository =
      TrustPinVerificationRepository();
  final AttestationRepository attestationRepository =
      TrustPinAttestRepository();

  ConfigurePinningUseCase configurePinningUseCase(Logger logger) =>
      ConfigurePinningUseCase(configurationRepository, logger);

  ConfigurePinningFromBundleUseCase configurePinningFromBundleUseCase(
    Logger logger,
  ) => ConfigurePinningFromBundleUseCase(configurationRepository, logger);

  TestPinnedConnectionUseCase testPinnedConnectionUseCase(Logger logger) =>
      TestPinnedConnectionUseCase(configurationRepository, {
        HttpClientKind.http: httpNetworkRepository,
        HttpClientKind.dio: dioNetworkRepository,
      }, logger);

  ValidateHostUseCase validateHostUseCase(Logger logger) => ValidateHostUseCase(
    configurationRepository,
    verificationRepository,
    logger,
  );

  SetUpAttestationUseCase setUpAttestationUseCase(Logger logger) =>
      SetUpAttestationUseCase(attestationRepository, logger);

  CallProtectedEndpointUseCase callProtectedEndpointUseCase(Logger logger) =>
      CallProtectedEndpointUseCase(attestationRepository, logger);

  CallSensitiveEndpointUseCase callSensitiveEndpointUseCase(Logger logger) =>
      CallSensitiveEndpointUseCase(attestationRepository, logger);

  SignOutSessionUseCase signOutSessionUseCase(Logger logger) =>
      SignOutSessionUseCase(attestationRepository, logger);

  ResetAttestationUseCase resetAttestationUseCase(Logger logger) =>
      ResetAttestationUseCase(attestationRepository, logger);

  void dispose() {
    httpNetworkRepository.close();
    dioNetworkRepository.close();
    final attestation = attestationRepository;
    if (attestation is TrustPinAttestRepository) {
      attestation.close();
    }
  }
}
