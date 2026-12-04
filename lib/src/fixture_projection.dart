/// The PostgreSQL representation a fixture reader expects for a returned column.
enum FixtureProjection {
  native(''),
  text('text'),
  integer('int8'),
  textArray('text[]');

  const FixtureProjection(this._cast);

  final String _cast;

  String select(String identifier) =>
      _cast.isEmpty ? identifier : '$identifier::$_cast as $identifier';
}
