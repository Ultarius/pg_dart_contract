/// Checked-in project configuration, generation and release checks.
///
/// Generated Dart is formatted with dart_style, which brings in the analyzer.
/// The testing libraries use `ContractProject` without this library, so tests
/// that only run a harness don't compile the analyzer.
library;

import 'package:dart_style/dart_style.dart';

import 'src/contract_project.dart';

export 'src/compatibility_mocks.dart' show generateDartCompatibilityMocks;
export 'src/contract_project.dart';

/// Generation with formatted Dart.
extension ContractArtifacts on ContractProject {
  /// Computes every artifact before writing any file, with Dart formatted
  /// unless the project sets `format_dart: false`. The same compilation and
  /// gap checks are used by live and offline checks.
  Map<String, String> artifacts(Map<String, dynamic> contract) {
    final formatter = DartFormatter(
      languageVersion: DartFormatter.latestLanguageVersion,
    );
    return compileArtifacts(
      contract,
      format: (source, destination) =>
          formatter.format(source, uri: destination),
    );
  }
}
