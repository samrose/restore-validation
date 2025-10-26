-- Catalog database schema for Suparestore
--
-- Stores expected PostgreSQL object catalogs for validation

CREATE TABLE IF NOT EXISTS catalog_versions (
  id SERIAL PRIMARY KEY,
  pg_version TEXT NOT NULL,
  migration_hash TEXT NOT NULL,
  created_at TIMESTAMPTZ DEFAULT NOW(),
  UNIQUE(pg_version, migration_hash)
);

CREATE TABLE IF NOT EXISTS catalog_extensions (
  id SERIAL PRIMARY KEY,
  pg_version TEXT NOT NULL,
  migration_hash TEXT NOT NULL,
  name TEXT NOT NULL,
  version TEXT,
  schema TEXT,
  UNIQUE(pg_version, migration_hash, name)
);

CREATE TABLE IF NOT EXISTS catalog_functions (
  id SERIAL PRIMARY KEY,
  pg_version TEXT NOT NULL,
  migration_hash TEXT NOT NULL,
  schema TEXT,
  name TEXT NOT NULL,
  args TEXT,
  definition TEXT,
  extension TEXT,
  UNIQUE(pg_version, migration_hash, schema, name, args)
);

CREATE TABLE IF NOT EXISTS catalog_types (
  id SERIAL PRIMARY KEY,
  pg_version TEXT NOT NULL,
  migration_hash TEXT NOT NULL,
  schema TEXT,
  name TEXT NOT NULL,
  kind TEXT,
  extension TEXT,
  UNIQUE(pg_version, migration_hash, schema, name)
);

CREATE TABLE IF NOT EXISTS catalog_operators (
  id SERIAL PRIMARY KEY,
  pg_version TEXT NOT NULL,
  migration_hash TEXT NOT NULL,
  schema TEXT,
  name TEXT NOT NULL,
  leftarg TEXT,
  rightarg TEXT,
  extension TEXT,
  UNIQUE(pg_version, migration_hash, schema, name, leftarg, rightarg)
);

CREATE TABLE IF NOT EXISTS catalog_casts (
  id SERIAL PRIMARY KEY,
  pg_version TEXT NOT NULL,
  migration_hash TEXT NOT NULL,
  source_type TEXT NOT NULL,
  target_type TEXT NOT NULL,
  context TEXT,
  extension TEXT,
  UNIQUE(pg_version, migration_hash, source_type, target_type)
);

CREATE TABLE IF NOT EXISTS catalog_settings (
  id SERIAL PRIMARY KEY,
  pg_version TEXT NOT NULL,
  migration_hash TEXT NOT NULL,
  name TEXT NOT NULL,
  setting TEXT,
  unit TEXT,
  category TEXT,
  UNIQUE(pg_version, migration_hash, name)
);

CREATE INDEX IF NOT EXISTS idx_catalog_versions_lookup ON catalog_versions(pg_version, migration_hash);
CREATE INDEX IF NOT EXISTS idx_catalog_extensions_lookup ON catalog_extensions(pg_version, migration_hash);
CREATE INDEX IF NOT EXISTS idx_catalog_functions_lookup ON catalog_functions(pg_version, migration_hash);
CREATE INDEX IF NOT EXISTS idx_catalog_types_lookup ON catalog_types(pg_version, migration_hash);
CREATE INDEX IF NOT EXISTS idx_catalog_operators_lookup ON catalog_operators(pg_version, migration_hash);
CREATE INDEX IF NOT EXISTS idx_catalog_casts_lookup ON catalog_casts(pg_version, migration_hash);
CREATE INDEX IF NOT EXISTS idx_catalog_settings_lookup ON catalog_settings(pg_version, migration_hash);
