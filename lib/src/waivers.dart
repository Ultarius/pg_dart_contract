/// Checks the metadata of a release-gate waiver, or returns null when it holds.
///
/// A waiver always needs a human `reason`. With [review], it also needs an
/// `owner`, a `review` tag such as a ticket, or an `expires` date. With
/// [complete], it needs all three. An `expires` date is checked whenever a
/// waiver has one, and it holds through that UTC calendar day.
String? waiverProblem(
  Object? value,
  DateTime now, {
  bool review = true,
  bool complete = false,
}) {
  if (value is! Map ||
      value['reason'] is! String ||
      (value['reason'] as String).trim().isEmpty) {
    return 'needs a human reason';
  }
  if (waiverExpiryProblem(value, now) case final problem?) return problem;
  bool given(String key) => switch (value[key]) {
    final String text => text.trim().isNotEmpty,
    _ => false,
  };
  if (complete) {
    final missing = [
      for (final key in ['owner', 'review', 'expires'])
        if (!given(key)) key,
    ];
    return missing.isEmpty
        ? null
        : 'needs ${missing.join(', ')} under require_all_waiver_fields';
  }
  if (!review || given('owner') || given('review') || given('expires')) {
    return null;
  }
  return 'needs an owner, review tag, or expiry';
}

/// Checks the `expires` date of a waiver, when it has one. Turning review
/// metadata off never turns this off: a date someone wrote down still ends the
/// waiver.
String? waiverExpiryProblem(Object? value, DateTime now) {
  if (value is! Map || !value.containsKey('expires')) return null;
  final expiry = value['expires'];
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
  return null;
}

/// The default policy of [waiverProblem]: a reason, and an owner, review tag or
/// expiry.
String? waiverReviewProblem(Object? value, DateTime now) =>
    waiverProblem(value, now);
