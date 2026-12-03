/// Checks the common metadata used by release-gate waivers. Expiry is inclusive
/// through the named UTC calendar day.
String? waiverReviewProblem(Object? value, DateTime now) {
  if (value is! Map ||
      value['reason'] is! String ||
      (value['reason'] as String).trim().isEmpty) {
    return 'needs a human reason';
  }
  final expiry = value['expires'];
  if (value.containsKey('expires')) {
    final date =
        expiry is String && RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(expiry)
        ? DateTime.tryParse('${expiry}T00:00:00Z')
        : null;
    if (date == null || date.toIso8601String().split('T').first != expiry) {
      return 'needs an expiry date in YYYY-MM-DD format';
    }
    final utc = now.toUtc();
    if (date.isBefore(DateTime.utc(utc.year, utc.month, utc.day))) {
      return 'expired on $expiry';
    }
  }
  if (value['owner'] case final String owner when owner.trim().isNotEmpty) {
    return null;
  }
  if (value['review'] case final String review when review.trim().isNotEmpty) {
    return null;
  }
  return expiry == null ? 'needs an owner, review tag, or expiry' : null;
}
