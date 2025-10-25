# Suparestore

PostgreSQL backup catalog generator and validator built with Nix and Elixir.

## Table of Contents

- [What Problem Does This Solve?](#what-problem-does-this-solve)
- [How It Works](#how-it-works)
- [Quick Start](#quick-start)
- [Detailed Usage](#detailed-usage)
- [Complete Workflow Examples](#complete-workflow-examples)
- [Architecture](#architecture)
- [Troubleshooting](#troubleshooting)
- [Advanced Use Cases](#advanced-use-cases)

## What Problem Does This Solve?

When working with PostgreSQL backups, especially across different versions or environments, you often need to answer:

- **"Does this backup have all the required extensions installed?"**
- **"Are all the custom functions present after restoration?"**
- **"What's different between my backup and the expected database state?"**
- **"How do I verify a backup is complete before deploying it?"**

Suparestore solves this by:

1. **Creating a "catalog"** - A complete inventory of what SHOULD be in a PostgreSQL database for a specific version + configuration
2. **Validating backups** - Comparing physical backups against the expected catalog
3. **Generating fixes** - Producing SQL scripts to repair missing or incorrect objects

### Key Benefits

✅ **Version-aware**: Catalogs are specific to PostgreSQL versions (13, 14, 15, 16, 17, etc.)
✅ **Configuration-aware**: Each migration file creates a unique catalog
✅ **Automated validation**: No manual checking of extensions, functions, types
✅ **Physical backup support**: Works directly with pg_basebackup output
✅ **Reproducible**: Built with Nix for exact version control

## How It Works

### The Catalog Concept

A **catalog** is a complete snapshot of all database objects for a specific:
- PostgreSQL version (e.g., "15")
- Migration file (identified by SHA256 hash)

The catalog stores:
- Extensions and their versions
- Custom functions (with full definitions)
- Custom types (enums, domains, etc.)
- Operators and casts
- Non-default settings

### Two-Step Process

```
┌─────────────────────┐
│  1. CATALOG         │
│  GENERATION         │
│                     │
│  PG 15 + migration  │──▶ Catalog DB
│  (clean instance)   │    (expected state)
└─────────────────────┘

┌─────────────────────┐
│  2. BACKUP          │
│  VALIDATION         │
│                     │
│  Physical backup    │──▶ Compare ──▶ SQL fixes
│  + Catalog DB       │
└─────────────────────┘
```

### Why This Approach?

Instead of manually maintaining compatibility rules, we:
1. Generate the "truth" (catalog) by actually running PostgreSQL with your migration
2. Compare backups against this truth
3. Show exactly what's missing or extra

## Quick Start

### Prerequisites

- **Nix** with flakes enabled
- **PostgreSQL** installed (for catalog database)
- **Physical backup** to validate (from pg_basebackup or file copy)

### 1. Set Up Catalog Database

Create a PostgreSQL database to store catalogs:

```bash
# Create the catalog database
createdb catalogs

# Initialize the schema
psql catalogs < sql/catalog_schema.sql
```

This creates tables to store catalog data: `catalog_versions`, `catalog_extensions`, `catalog_functions`, etc.

### 2. Generate Your First Catalog

Create a catalog for your PostgreSQL version and migration:

```bash
nix run .#generate-catalog -- \
  --pg-version 15 \
  --pg-bin /nix/store/xxx-postgresql-15.x/bin \
  --migration ./examples/minimal.sql \
  --catalog-db postgresql://localhost/catalogs
```

**What this does:**
1. Starts a temporary PostgreSQL 15 instance
2. Applies `minimal.sql` migration
3. Extracts all database objects from `pg_catalog.*` tables
4. Stores the catalog in your catalog database
5. Cleans up the temporary instance

### 3. Validate a Backup

Compare a physical backup against the catalog:

```bash
nix run .#validate-backup -- \
  --backup-dir /path/to/physical/backup \
  --pg-bin /nix/store/xxx-postgresql-15.x/bin \
  --migration ./examples/minimal.sql \
  --catalog-db postgresql://localhost/catalogs \
  --output fixes.sql
```

**What this does:**
1. Reads backup metadata (PG_VERSION, directory structure)
2. Starts a minimal PostgreSQL instance using the backup as data directory
3. Extracts catalog from the backup
4. Compares with expected catalog from catalog database
5. Generates `fixes.sql` with CREATE statements for missing objects
6. Stops the temporary instance

### 4. Review and Apply Fixes

```bash
# Review what's missing or different
cat fixes.sql

# Apply fixes to a restored database (if needed)
psql my-restored-db < fixes.sql
```

## Detailed Usage

### Finding PostgreSQL Binary Paths

You need to provide `--pg-bin` pointing to the PostgreSQL binaries that **match your backup's version**.

#### Using Nix

```bash
# List available PostgreSQL versions in the dev shell
nix develop
which postgres  # Shows current version

# Get specific version paths from the flake
nix build nixpkgs#postgresql_15
ls result/bin/  # Contains postgres, pg_ctl, psql, etc.

# Or use directly from store (find with nix-store --query)
--pg-bin /nix/store/xxx-postgresql-15.6/bin
```

#### Using System PostgreSQL

```bash
# If you have multiple versions installed
--pg-bin /usr/lib/postgresql/15/bin   # Debian/Ubuntu
--pg-bin /usr/pgsql-15/bin            # RHEL/CentOS
--pg-bin $(which postgres | xargs dirname)  # Current PATH version
```

### Version Matching

⚠️ **CRITICAL**: The PostgreSQL binaries MUST match your backup's version!

```bash
# Check backup version
cat /path/to/backup/PG_VERSION
# Output: 15

# Use PostgreSQL 15 binaries (NOT 14, 16, or 17!)
--pg-bin /nix/store/xxx-postgresql-15.x/bin
```

**Why?** PostgreSQL data files are not forward/backward compatible. A PG 15 backup cannot be read by PG 14 or PG 16 binaries.

### Command Reference

#### generate-catalog

**Purpose**: Create a catalog of expected database objects

**Required Arguments:**
- `--pg-version VERSION` - PostgreSQL major version (e.g., "15")
- `--pg-bin PATH` - Path to PostgreSQL bin directory
- `--migration FILE` - SQL migration file defining database state
- `--catalog-db URL` - Catalog database connection string

**Example:**
```bash
nix run .#generate-catalog -- \
  --pg-version 15 \
  --pg-bin /nix/store/lwlz.../postgresql-15.6/bin \
  --migration ./examples/supabase.sql \
  --catalog-db postgresql://postgres@localhost:5435/catalogs
```

**Output:**
```
Starting catalog generation...
PostgreSQL version: 15
Migration file: ./examples/supabase.sql
Catalog DB: postgresql://postgres@localhost:5435/catalogs
Setting up temporary PostgreSQL in /tmp/pgtemp_123
Running migration: ./examples/supabase.sql
✓ Migration completed successfully
Extracting catalog data...
Storing catalog (6 categories)...
✓ Catalog generation completed successfully
```

#### validate-backup

**Purpose**: Validate a physical backup against expected catalog

**Required Arguments:**
- `--backup-dir PATH` - Path to physical backup directory
- `--pg-bin PATH` - Path to PostgreSQL bin directory (must match backup version!)
- `--migration FILE` - Migration file used to generate the catalog
- `--catalog-db URL` - Catalog database connection string
- `--output FILE` - Output SQL file (default: fixes.sql)

**Example:**
```bash
nix run .#validate-backup -- \
  --backup-dir /backups/prod-2025-01-15 \
  --pg-bin /nix/store/lwlz.../postgresql-15.6/bin \
  --migration ./examples/supabase.sql \
  --catalog-db postgresql://postgres@localhost:5435/catalogs \
  --output prod-fixes.sql
```

**Output:**
```
Starting backup validation...
Backup directory: /backups/prod-2025-01-15
PostgreSQL bin: /nix/store/.../postgresql-15.6/bin
Migration: ./examples/supabase.sql
Catalog DB: postgresql://postgres@localhost:5435/catalogs
Reading backup information...
✓ Detected PostgreSQL version: 15
Starting minimal PostgreSQL instance for backup...
✓ PostgreSQL started on port 27543
Extracting catalog from backup...
Stopping PostgreSQL...
Fetching expected catalog for PG 15, hash a3c7f8e2...
✓ Expected catalog: 3 extensions, 5 functions, 2 types
Comparing catalogs...
Generating SQL fixes...
✓ Wrote fixes to prod-fixes.sql

Validation Summary:
==================
Missing:
  Extensions: 2
  Functions:  3
  Types:      1

Extra (not in catalog):
  Extensions: 0
  Functions:  1
  Types:      0

Missing extensions:
  - pgcrypto 1.3
  - pg_trgm 1.6
```

## Complete Workflow Examples

### Example 1: Supabase-like Database Validation

**Scenario**: You have physical backups of Supabase databases and want to ensure they have all required extensions.

```bash
# 1. Create catalog database (one time)
createdb catalogs
psql catalogs < sql/catalog_schema.sql

# 2. Generate catalog for Supabase on PG 15
nix run .#generate-catalog -- \
  --pg-version 15 \
  --pg-bin /nix/store/.../postgresql-15.6/bin \
  --migration ./examples/supabase.sql \
  --catalog-db postgresql://postgres@localhost:5435/catalogs

# 3. Validate a production backup
nix run .#validate-backup -- \
  --backup-dir /backups/customer-db-20250123 \
  --pg-bin /nix/store/.../postgresql-15.6/bin \
  --migration ./examples/supabase.sql \
  --catalog-db postgresql://postgres@localhost:5435/catalogs \
  --output customer-fixes.sql

# 4. Review differences
cat customer-fixes.sql

# 5. If backup is missing objects, restore and apply fixes
# (Assuming you've restored the backup to a running database)
psql -d customer_db < customer-fixes.sql
```

### Example 2: Multi-Version Testing

**Scenario**: Testing a migration across PostgreSQL 14, 15, and 16.

```bash
# Generate catalogs for each version
for version in 14 15 16; do
  echo "Generating catalog for PostgreSQL $version..."

  nix run .#generate-catalog -- \
    --pg-version $version \
    --pg-bin /nix/store/.../postgresql-$version.x/bin \
    --migration ./my-app-migration.sql \
    --catalog-db postgresql://localhost/catalogs
done

# Query differences
psql catalogs <<SQL
SELECT
  pg_version,
  COUNT(DISTINCT name) as extension_count
FROM catalog_extensions
GROUP BY pg_version
ORDER BY pg_version;
SQL
```

### Example 3: Creating Test Backup for Validation

```bash
# Create a test database with migration
TMPDIR=$(mktemp -d)
initdb -D $TMPDIR/source
pg_ctl -D $TMPDIR/source -l $TMPDIR/pg.log -o "-p 15433" start
sleep 2

# Apply migration
psql -h localhost -p 15433 -d postgres -f ./examples/minimal.sql

# Take physical backup
pg_basebackup -h localhost -p 15433 -D $TMPDIR/backup -Fp -Xs -P

# Stop source
pg_ctl -D $TMPDIR/source stop

# Now validate
nix run .#validate-backup -- \
  --backup-dir $TMPDIR/backup \
  --pg-bin $(which postgres | xargs dirname) \
  --migration ./examples/minimal.sql \
  --catalog-db postgresql://localhost/catalogs \
  --output test-fixes.sql

# Cleanup
rm -rf $TMPDIR
```

## Architecture

### Components

```
┌─────────────────────────────────────────┐
│  Nix Flake (flake.nix)                  │
│                                          │
│  ┌────────────────────────────────────┐ │
│  │ Embedded Elixir Scripts            │ │
│  │  - catalog_generator.exs           │ │
│  │  - backup_validator.exs            │ │
│  │                                    │ │
│  │ Dependencies:                      │ │
│  │  - Postgrex (PostgreSQL driver)    │ │
│  │  - Jason (JSON encoding)           │ │
│  └────────────────────────────────────┘ │
│                                          │
│  ┌────────────────────────────────────┐ │
│  │ PostgreSQL Binaries (via Nix)      │ │
│  │  - postgresql_13                   │ │
│  │  - postgresql_14                   │ │
│  │  - postgresql_15                   │ │
│  │  - postgresql_16                   │ │
│  └────────────────────────────────────┘ │
└─────────────────────────────────────────┘

┌─────────────────────────────────────────┐
│  Catalog Database (PostgreSQL)          │
│                                          │
│  Tables:                                 │
│  - catalog_versions                      │
│  - catalog_extensions                    │
│  - catalog_functions                     │
│  - catalog_types                         │
│  - catalog_operators                     │
│  - catalog_casts                         │
│  - catalog_settings                      │
└─────────────────────────────────────────┘
```

### How Catalog Generation Works

1. **Parse arguments** - Version, migration file, catalog DB URL
2. **Setup temp PostgreSQL**:
   ```bash
   initdb -D /tmp/pgtemp_xxx
   pg_ctl start -D /tmp/pgtemp_xxx -p 15432
   ```
3. **Apply migration** via `psql -f migration.sql`
4. **Extract catalog** by querying:
   ```sql
   SELECT * FROM pg_extension;
   SELECT * FROM pg_proc WHERE ...;
   SELECT * FROM pg_type WHERE ...;
   -- etc.
   ```
5. **Store in catalog DB** with keys: (pg_version, migration_hash)
6. **Cleanup** temp instance

### How Backup Validation Works

1. **Verify backup structure** - Check for PG_VERSION, base/, global/
2. **Read PG version** from backup/PG_VERSION
3. **Start minimal PostgreSQL** pointing at backup:
   ```bash
   pg_ctl start -D /path/to/backup -p 27543 \
     -c shared_buffers=128MB -c max_connections=10
   ```
4. **Extract backup catalog** - Same queries as generation
5. **Stop PostgreSQL** - Backup is read-only, no changes
6. **Fetch expected catalog** from catalog DB (by version + migration hash)
7. **Compare**:
   - Missing objects: In catalog but not in backup
   - Extra objects: In backup but not in catalog
8. **Generate SQL** fixes for missing objects

### Why Start PostgreSQL for Validation?

**Pros:**
- ✅ Works across all PG versions
- ✅ Handles binary format automatically
- ✅ Only reads catalog pages (tiny overhead)
- ✅ No custom binary parsing needed

**Performance:**
- Memory: ~128MB (minimal shared_buffers)
- Time: 3-5 seconds startup + query time
- Disk I/O: Only catalog tables (KB/MB, not GB)

**Alternative considered**: Direct binary parsing of heap files
- ❌ Complex (500+ lines of brittle code)
- ❌ Version-specific format handling
- ❌ TOAST table complexity
- ❌ Alignment and null bitmap handling

## Troubleshooting

### Error: "could not start server"

**Cause**: Version mismatch between pg_bin and backup

```bash
# Check backup version
cat /path/to/backup/PG_VERSION  # e.g., "15"

# Ensure --pg-bin matches
--pg-bin /nix/store/.../postgresql-15.x/bin  # ✅ Matches
--pg-bin /nix/store/.../postgresql-17.x/bin  # ❌ Wrong version!
```

### Error: "PG_VERSION not found"

**Cause**: Not a valid physical backup directory

Physical backups must have:
```
backup/
├── PG_VERSION
├── base/
├── global/
└── pg_wal/
```

If you have a logical backup (`.dump` file from pg_dump), this tool doesn't support that yet.

### Error: "No catalog found for version X hash Y"

**Cause**: You haven't generated a catalog for this version + migration combination

**Solution**: Generate the catalog first:
```bash
nix run .#generate-catalog -- \
  --pg-version X \
  --pg-bin ... \
  --migration ./same-migration-used-in-validation.sql \
  --catalog-db postgresql://localhost/catalogs
```

### Warning: Unused variable "fixes"

This is a harmless Elixir compiler warning about variable shadowing. The tool still works correctly. Will be fixed in a future update.

## Advanced Use Cases

### Track Extension Changes Between Versions

```sql
-- Compare PostGIS functions across PostgreSQL versions
SELECT
  pg_version,
  COUNT(*) as function_count
FROM catalog_functions
WHERE extension = 'postgis'
GROUP BY pg_version;
```

### Find Version-Specific Functions

```sql
-- Functions that exist in PG 15 but not PG 14
SELECT schema, name, args
FROM catalog_functions
WHERE pg_version = '15'
  AND (schema, name, args) NOT IN (
    SELECT schema, name, args
    FROM catalog_functions
    WHERE pg_version = '14'
  );
```

### Audit Backup Completeness

```bash
# Validate all backups in a directory
for backup in /backups/*; do
  echo "Validating $backup..."
  nix run .#validate-backup -- \
    --backup-dir "$backup" \
    --pg-bin /nix/store/.../postgresql-15.x/bin \
    --migration ./production.sql \
    --catalog-db postgresql://localhost/catalogs \
    --output "$(basename $backup)-fixes.sql"
done
```

### Migration Impact Analysis

Before deploying a new migration:

```bash
# 1. Generate catalog with OLD migration
nix run .#generate-catalog -- \
  --migration ./migration-v1.sql \
  --catalog-db postgresql://localhost/catalogs \
  ...

# 2. Generate catalog with NEW migration
nix run .#generate-catalog -- \
  --migration ./migration-v2.sql \
  --catalog-db postgresql://localhost/catalogs \
  ...

# 3. Query differences
psql catalogs <<SQL
-- New functions added
SELECT name FROM catalog_functions
WHERE migration_hash = '<v2-hash>'
  AND name NOT IN (
    SELECT name FROM catalog_functions
    WHERE migration_hash = '<v1-hash>'
  );
SQL
```

## Development

### Enter Development Shell

```bash
nix develop
```

Provides:
- Elixir with Mix
- PostgreSQL 13, 14, 15, 16
- All development tools

### Run Scripts Directly

```bash
# After nix develop
elixir /nix/store/.../catalog_generator.exs --help
```

### Modify and Test

```bash
# Edit flake.nix
vim flake.nix

# Test changes
nix run .#generate-catalog -- --help
```

## Project Structure

```
suparestore/
├── flake.nix              # Nix flake with embedded Elixir scripts
├── sql/
│   └── catalog_schema.sql # Catalog database schema (7 tables)
├── examples/
│   ├── minimal.sql        # Basic test migration
│   └── supabase.sql       # Supabase-like migration with extensions
├── .gitignore
└── README.md              # This file
```

## Test Suite

Suparestore includes a comprehensive property-based test suite that validates the tool against real Supabase Postgres releases with WAL-G backups.

### Overview

The test suite:
- Tests against actual Supabase Postgres releases (via Nix flakes)
- Uses WAL-G to create local physical backups
- Employs property-based testing to generate random database schemas
- Validates catalog generation and backup validation across versions
- Automatically sets up, runs tests, and cleans up

### Running Tests

```bash
# Run all tests with default versions
nix run .#test-suite

# Test specific Supabase Postgres versions
nix run .#test-suite -- --versions v17.0.0,v16.5.1,v15.8.0

# Run more test cases per version
nix run .#test-suite -- --num-tests 50

# Verbose output
nix run .#test-suite -- --verbose
```

### Test Flow

For each Supabase Postgres version:

1. **Setup**: Start Postgres via `nix run github:supabase/postgres/<tag>#start-server`
2. **Catalog Generation**: Generate expected catalog for this version
3. **Schema Generation**: Randomly create:
   - 3-10 extensions in correct schemas
   - Tables with RLS policies
   - Functions and triggers
   - Test data
4. **Backup Creation**: Create physical backup with WAL-G (local storage only)
5. **Validation**: Validate backup against catalog
6. **Verification**: Assert all objects are present and correct
7. **Cleanup**: Stop Postgres, remove temp files

### Configuration

Test suite can be configured via command-line flags:

- `--versions` - Comma-separated list of Supabase Postgres git tags (default: v17.0.0,v16.5.1)
- `--num-tests` - Number of property test cases per version (default: 10)
- `--catalog-db` - Catalog database URL (default: postgresql://localhost/suparestore_test_catalogs)
- `--keep-artifacts` - Don't clean up backups and temp files after tests
- `--verbose` - Detailed output

### Extension Schema Detection

The test suite automatically detects which schema each extension should be installed in by parsing the Supabase Postgres test suite:
- https://github.com/supabase/postgres/tree/INDATA-152/nix/tests/sql

Extensions are randomly selected and installed in their correct schemas (e.g., `pgsodium` in `pgsodium` schema, `uuid-ossp` in `public`).

## Future Enhancements

- [ ] Table schema comparison (columns, constraints)
- [ ] Index comparison
- [ ] View comparison
- [ ] Trigger comparison
- [ ] Permission/grant comparison
- [ ] Sequence value tracking
- [ ] Configuration parameter comparison (postgresql.conf)
- [ ] pg_hba.conf validation
- [ ] WAL configuration validation
- [ ] Replication slot tracking
- [ ] Logical backup support (pg_dump files)
- [ ] Web UI for browsing catalogs
- [ ] CI/CD integration examples
- [ ] Prometheus metrics export
- [ ] Slack/email notifications for validation failures

## Contributing

This is a Nix flake project. To contribute:

1. Ensure Nix with flakes is enabled
2. Make changes to `flake.nix`
3. Test with `nix run .#generate-catalog` and `nix run .#validate-backup`
4. Update README if adding features
5. Submit pull request

## License

[Add your license here]

## Credits

Built with:
- [Nix](https://nixos.org/) - Reproducible builds
- [Elixir](https://elixir-lang.org/) - Scripting
- [Postgrex](https://github.com/elixir-ecto/postgrex) - PostgreSQL driver
- [PostgreSQL](https://www.postgresql.org/) - The database itself
