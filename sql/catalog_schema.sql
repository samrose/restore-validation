-- Catalog Database Schema
-- Stores PostgreSQL version catalogs for backup validation

-- Catalog versions table
CREATE TABLE IF NOT EXISTS catalog_versions (
    id SERIAL PRIMARY KEY,
    pg_version TEXT NOT NULL,
    migration_hash TEXT NOT NULL,
    created_at TIMESTAMP NOT NULL DEFAULT NOW(),
    UNIQUE(pg_version, migration_hash)
);

CREATE INDEX IF NOT EXISTS idx_catalog_versions_lookup
    ON catalog_versions(pg_version, migration_hash);

-- Extensions catalog
CREATE TABLE IF NOT EXISTS catalog_extensions (
    id SERIAL PRIMARY KEY,
    pg_version TEXT NOT NULL,
    migration_hash TEXT NOT NULL,
    name TEXT NOT NULL,
    version TEXT NOT NULL,
    schema TEXT NOT NULL,
    FOREIGN KEY (pg_version, migration_hash)
        REFERENCES catalog_versions(pg_version, migration_hash)
        ON DELETE CASCADE,
    UNIQUE(pg_version, migration_hash, name)
);

CREATE INDEX IF NOT EXISTS idx_catalog_extensions_lookup
    ON catalog_extensions(pg_version, migration_hash);

-- Functions catalog
CREATE TABLE IF NOT EXISTS catalog_functions (
    id SERIAL PRIMARY KEY,
    pg_version TEXT NOT NULL,
    migration_hash TEXT NOT NULL,
    schema TEXT NOT NULL,
    name TEXT NOT NULL,
    args TEXT,
    definition TEXT NOT NULL,
    extension TEXT,
    FOREIGN KEY (pg_version, migration_hash)
        REFERENCES catalog_versions(pg_version, migration_hash)
        ON DELETE CASCADE,
    UNIQUE(pg_version, migration_hash, schema, name, args)
);

CREATE INDEX IF NOT EXISTS idx_catalog_functions_lookup
    ON catalog_functions(pg_version, migration_hash);

CREATE INDEX IF NOT EXISTS idx_catalog_functions_extension
    ON catalog_functions(extension) WHERE extension IS NOT NULL;

-- Types catalog
CREATE TABLE IF NOT EXISTS catalog_types (
    id SERIAL PRIMARY KEY,
    pg_version TEXT NOT NULL,
    migration_hash TEXT NOT NULL,
    schema TEXT NOT NULL,
    name TEXT NOT NULL,
    kind TEXT NOT NULL, -- 'b' = base, 'd' = domain, 'e' = enum, 'r' = range, etc.
    extension TEXT,
    FOREIGN KEY (pg_version, migration_hash)
        REFERENCES catalog_versions(pg_version, migration_hash)
        ON DELETE CASCADE,
    UNIQUE(pg_version, migration_hash, schema, name)
);

CREATE INDEX IF NOT EXISTS idx_catalog_types_lookup
    ON catalog_types(pg_version, migration_hash);

CREATE INDEX IF NOT EXISTS idx_catalog_types_extension
    ON catalog_types(extension) WHERE extension IS NOT NULL;

-- Operators catalog
CREATE TABLE IF NOT EXISTS catalog_operators (
    id SERIAL PRIMARY KEY,
    pg_version TEXT NOT NULL,
    migration_hash TEXT NOT NULL,
    schema TEXT NOT NULL,
    name TEXT NOT NULL,
    leftarg TEXT,
    rightarg TEXT,
    extension TEXT,
    FOREIGN KEY (pg_version, migration_hash)
        REFERENCES catalog_versions(pg_version, migration_hash)
        ON DELETE CASCADE,
    UNIQUE(pg_version, migration_hash, schema, name, leftarg, rightarg)
);

CREATE INDEX IF NOT EXISTS idx_catalog_operators_lookup
    ON catalog_operators(pg_version, migration_hash);

-- Casts catalog
CREATE TABLE IF NOT EXISTS catalog_casts (
    id SERIAL PRIMARY KEY,
    pg_version TEXT NOT NULL,
    migration_hash TEXT NOT NULL,
    source_type TEXT NOT NULL,
    target_type TEXT NOT NULL,
    context TEXT NOT NULL, -- 'e' = explicit, 'a' = assignment, 'i' = implicit
    extension TEXT,
    FOREIGN KEY (pg_version, migration_hash)
        REFERENCES catalog_versions(pg_version, migration_hash)
        ON DELETE CASCADE,
    UNIQUE(pg_version, migration_hash, source_type, target_type)
);

CREATE INDEX IF NOT EXISTS idx_catalog_casts_lookup
    ON catalog_casts(pg_version, migration_hash);

-- Settings catalog
CREATE TABLE IF NOT EXISTS catalog_settings (
    id SERIAL PRIMARY KEY,
    pg_version TEXT NOT NULL,
    migration_hash TEXT NOT NULL,
    name TEXT NOT NULL,
    setting TEXT NOT NULL,
    unit TEXT,
    category TEXT,
    FOREIGN KEY (pg_version, migration_hash)
        REFERENCES catalog_versions(pg_version, migration_hash)
        ON DELETE CASCADE,
    UNIQUE(pg_version, migration_hash, name)
);

CREATE INDEX IF NOT EXISTS idx_catalog_settings_lookup
    ON catalog_settings(pg_version, migration_hash);

-- Helper view: Latest catalogs by version
CREATE OR REPLACE VIEW latest_catalogs AS
SELECT DISTINCT ON (pg_version)
    id,
    pg_version,
    migration_hash,
    created_at
FROM catalog_versions
ORDER BY pg_version, created_at DESC;

-- Comments for documentation
COMMENT ON TABLE catalog_versions IS
    'Master table tracking each PG version + migration combination cataloged';

COMMENT ON TABLE catalog_extensions IS
    'Extensions installed in each cataloged version';

COMMENT ON TABLE catalog_functions IS
    'Functions (including those from extensions) in each cataloged version';

COMMENT ON TABLE catalog_types IS
    'Custom types (enums, domains, etc.) in each cataloged version';

COMMENT ON TABLE catalog_operators IS
    'Custom operators in each cataloged version';

COMMENT ON TABLE catalog_casts IS
    'Type casts in each cataloged version';

COMMENT ON TABLE catalog_settings IS
    'Non-default PostgreSQL settings in each cataloged version';
