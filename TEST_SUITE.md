# Suparestore Test Suite Implementation

## Overview

A comprehensive property-based test suite for validating PostgreSQL backups created with WAL-G against real Supabase Postgres releases. The test suite is implemented as an embedded Elixir escript within the Nix flake, following the same pattern as the catalog generator and backup validator.

## Architecture

### Components

1. **SuparestoreTest** - Main orchestrator module
   - Parses command-line arguments
   - Coordinates test execution across versions
   - Manages overall test lifecycle

2. **SupabasePostgres** - Postgres instance manager
   - Starts Supabase Postgres via `nix run github:supabase/postgres/<tag>`
   - Manages temporary directories and ports
   - Handles graceful shutdown and cleanup

3. **ExtensionSchemaMap** - Extension schema mapping
   - Maps extensions to their correct schemas (e.g., `pgsodium` → `pgsodium` schema)
   - Based on Supabase Postgres conventions
   - Defaults to `public` schema for unmapped extensions

4. **Property-Based Test Generator**
   - Randomly selects 3-10 extensions per test case
   - Generates random tables (2-5 per test)
   - Creates RLS policies automatically
   - Generates test functions
   - Creates test data

5. **WAL-G Integration**
   - Creates local physical backups using WAL-G
   - Configures WAL-G for local file storage (no S3/Glacier)
   - Extracts backups for validation
   - Uses `WALG_FILE_PREFIX` for local storage

6. **Validation Integration**
   - Leverages existing `validate-backup` tool
   - Compares backup against generated catalog
   - Verifies all extensions, functions, and types are present

## Test Flow

```
For each Supabase Postgres version (e.g., v17.0.0, v16.5.1):
  1. Extract major version (17, 16, etc.)
  2. Start Supabase Postgres instance via Nix
  3. Connect and discover available extensions
  4. Generate random test migration:
     - Select 3-10 random extensions
     - Install in correct schemas
     - Create 2-5 tables with RLS
     - Create test functions
     - Generate RLS policies
  5. Apply migration to database
  6. Run N property test cases:
     For each test case:
       a. Create WAL-G backup of database
       b. Extract backup to temp directory
       c. Validate backup against catalog
       d. Verify no missing objects
  7. Cleanup: stop Postgres, remove temp files
```

## Usage

### Basic Usage

```bash
# Run with default versions (v17.0.0, v16.5.1)
nix run .#test-suite

# Show help
nix run .#test-suite -- --help
```

### Advanced Usage

```bash
# Test specific Supabase Postgres versions
nix run .#test-suite -- --versions v17.0.0,v16.5.1,v15.8.0

# Run more test cases per version
nix run .#test-suite -- --num-tests 50

# Verbose output with detailed logs
nix run .#test-suite -- --verbose

# Keep artifacts for debugging
nix run .#test-suite -- --keep-artifacts --verbose

# Custom catalog database
nix run .#test-suite -- \
  --catalog-db postgresql://localhost:5432/my_test_catalogs \
  --verbose
```

## Configuration Options

| Option | Description | Default |
|--------|-------------|---------|
| `--versions` | Comma-separated list of Supabase Postgres git tags | `v17.0.0,v16.5.1` |
| `--num-tests` | Number of property test cases per version | `10` |
| `--catalog-db` | Catalog database connection URL | `postgresql://localhost/suparestore_test_catalogs` |
| `--keep-artifacts` | Don't clean up temp files after tests | `false` |
| `--verbose` | Show detailed output for debugging | `false` |

## Extension Schema Mappings

Based on Supabase Postgres conventions:

| Extension | Schema |
|-----------|--------|
| `pgsodium` | `pgsodium` |
| `pg_graphql` | `graphql` |
| `vault` | `vault` |
| `supabase_vault` | `vault` |
| `pg_net` | `extensions` |
| `http` | `extensions` |
| `pg_cron` | `extensions` |
| Others | `public` (default) |

## WAL-G Integration Details

### Local Storage Configuration

The test suite uses WAL-G with local file storage only:

```bash
# Environment variables
WALG_FILE_PREFIX=/tmp/suparestore-tests/backup_1/walg
PGHOST=localhost
PGPORT=15432
PGUSER=postgres
PGDATABASE=postgres
```

### Backup Process

1. **Create backup**: `wal-g backup-push <data_dir>`
   - Creates compressed backup in `$WALG_FILE_PREFIX/basebackups_005/`
   - Includes WAL files in `$WALG_FILE_PREFIX/wal_005/`

2. **List backups**: `wal-g backup-list --json`
   - Returns JSON list of available backups
   - Includes backup name, time, and metadata

3. **Fetch backup**: `wal-g backup-fetch <dest_dir> <backup_name>`
   - Extracts backup to destination directory
   - Creates standard PostgreSQL data directory structure

## Generated Test Schema

Each test case generates:

### Extensions
- 3-10 randomly selected extensions
- Installed in correct schemas
- Schema created if needed

### Tables
```sql
CREATE TABLE public.test_table_1 (
  id BIGSERIAL PRIMARY KEY,
  data TEXT,
  created_at TIMESTAMPTZ DEFAULT NOW()
);

ALTER TABLE public.test_table_1 ENABLE ROW LEVEL SECURITY;
```

### Functions
```sql
CREATE OR REPLACE FUNCTION public.test_function()
RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
  RAISE NOTICE 'Test function executed';
END;
$$;
```

### RLS Policies
```sql
CREATE POLICY test_policy_1 ON public.test_table_1
  FOR ALL
  USING (true);
```

## Dependencies

### Nix Packages
- `elixir` - Elixir runtime
- `postgresql_15`, `postgresql_16`, `postgresql_17` - PostgreSQL binaries
- `wal-g` - WAL-G backup tool

### Elixir Dependencies (via Mix.install)
- `postgrex ~> 0.17` - PostgreSQL driver
- `jason ~> 1.4` - JSON encoding/decoding
- `stream_data ~> 1.0` - Property-based testing library

## Implementation Details

### Test Case Structure

```elixir
defp run_single_test_case(pg_info, migration_file, test_num, opts) do
  backup_dir = Path.join(pg_info.temp_dir, "backup_#{test_num}")

  with :ok <- create_walg_backup(pg_info, backup_dir, opts),
       :ok <- validate_backup_against_catalog(pg_info, backup_dir, migration_file, opts) do
    :ok
  else
    {:error, reason} -> {:error, reason}
  end
end
```

### Backup Validation

```elixir
defp validate_backup_against_catalog(pg_info, backup_dir, migration_file, opts) do
  extracted_dir = Path.join(backup_dir, "extracted")
  fixes_file = Path.join(backup_dir, "fixes.sql")

  # Use existing validate-backup tool
  System.cmd("nix", [
    "run", ".#validate-backup", "--",
    "--backup-dir", extracted_dir,
    "--pg-bin", pg_bin,
    "--migration", migration_file,
    "--catalog-db", opts.catalog_db,
    "--output", fixes_file
  ])

  # Check if any fixes were generated
  check_validation_result(fixes_file, output, opts)
end
```

## Example Output

### Verbose Mode

```
Suparestore Test Suite
==================================================
Versions: v17.0.0, v16.5.1
Test cases per version: 10
Catalog DB: postgresql://localhost/suparestore_test_catalogs

Testing Supabase Postgres v17.0.0...
  Starting Supabase Postgres v17.0.0 on port 15432...
  Generating test migration...
    Selected extensions: uuid-ossp, pgcrypto, pg_trgm
  Generating catalog...
  Running 10 property test cases...
    Test case 1...
      Creating WAL-G backup...
      Extracting WAL-G backup...
      Validating backup against catalog...
        All objects present in backup
      ✓ Test case 1 passed
    Test case 2...
      Creating WAL-G backup...
      Extracting WAL-G backup...
      Validating backup against catalog...
        All objects present in backup
      ✓ Test case 2 passed
    ...
  ✓ v17.0.0 passed
  Cleaning up...

Testing Supabase Postgres v16.5.1...
  ...

✓ All tests passed!
```

### Non-Verbose Mode

```
Testing Supabase Postgres v17.0.0...
  ✓ v17.0.0 passed
Testing Supabase Postgres v16.5.1...
  ✓ v16.5.1 passed

✓ All tests passed!
```

## Troubleshooting

### Test Failures

If tests fail, use `--verbose` and `--keep-artifacts` to debug:

```bash
nix run .#test-suite -- --verbose --keep-artifacts
```

This will:
- Show detailed output for each step
- Keep temporary directories and backup files
- Display full error messages

### Common Issues

1. **Port conflicts**: The test suite uses random ports (15000-16000)
2. **Disk space**: WAL-G backups require temporary disk space
3. **Supabase Postgres versions**: Ensure the git tags exist in `github:supabase/postgres`
4. **Catalog database**: Must be created and initialized before running tests

### Inspecting Artifacts

When using `--keep-artifacts`, files are kept in:

```
/tmp/suparestore_test_<ref>/
├── backup_1/
│   ├── walg/
│   │   ├── basebackups_005/  # Compressed WAL-G backups
│   │   └── wal_005/          # WAL files
│   ├── extracted/            # Extracted backup for validation
│   └── fixes.sql             # Generated fixes (should be empty)
├── backup_2/
│   └── ...
└── migration_<ref>.sql       # Generated test migration
```

## Future Enhancements

- [ ] Fetch extension schemas from Supabase Postgres tests dynamically
- [ ] Add property-based data generators for extension-specific types
- [ ] Test incremental backups (delta backups with WAL-G)
- [ ] Add support for custom extension lists
- [ ] Parallel test execution across versions
- [ ] Generate HTML test reports
- [ ] Add performance benchmarking
- [ ] Test backup restore and recovery

## Contributing

To modify the test suite:

1. Edit the embedded Elixir script in `flake.nix` (search for `testSuiteScript`)
2. Test changes: `nix run .#test-suite -- --verbose`
3. Check flake syntax: `nix flake check`

## Credits

Built with:
- [WAL-G](https://github.com/wal-g/wal-g) - PostgreSQL backup archival tool
- [Supabase Postgres](https://github.com/supabase/postgres) - PostgreSQL distribution
- [StreamData](https://github.com/whatyouhide/stream_data) - Property-based testing
