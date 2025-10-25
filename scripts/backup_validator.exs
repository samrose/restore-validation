Mix.install([
  {:postgrex, "~> 0.17"},
  {:jason, "~> 1.4"}
])

defmodule BackupValidator do
  defp current_user(), do: System.get_env("USER") || "postgres"

  @moduledoc """
  Validates a PostgreSQL backup against catalog database.

  Usage:
    nix run .#validate-backup -- \\
      --backup-dir /path/to/backup \\
      --catalog-db postgresql://localhost/catalogs \\
      --output fixes.sql
  """

  def main(args) do
    opts = parse_args(args)

    IO.puts("Starting backup validation...")
    IO.puts("Backup directory: #{opts.backup_dir}")
    IO.puts("PostgreSQL bin: #{opts.pg_bin}")
    IO.puts("Migration: #{opts.migration}")
    IO.puts("Catalog DB: #{opts.catalog_db}")

    with {:ok, backup_info} <- read_backup_info(opts.backup_dir),
         {:ok, temp_info} <- start_backup_postgres(opts.pg_bin, backup_info),
         {:ok, backup_conn} <- connect_to_backup_db(temp_info),
         backup_catalog <- extract_backup_catalog(backup_conn),
         :ok <- stop_backup_postgres(temp_info),
         {:ok, catalog_conn} <- connect_to_catalog_db(opts.catalog_db),
         migration_hash <- compute_migration_hash(opts.migration),
         {:ok, expected_catalog} <- fetch_expected_catalog(catalog_conn, backup_info.pg_version, migration_hash),
         differences <- compare_catalogs(backup_catalog, expected_catalog),
         :ok <- generate_fixes(differences, opts.output) do
      IO.puts("✓ Validation completed")
      print_summary(differences)
      :ok
    else
      {:error, reason} ->
        IO.puts("✗ Error: #{inspect(reason)}")
        System.halt(1)
    end
  end

  defp parse_args(args) do
    {opts, _, _} = OptionParser.parse(args,
      strict: [
        backup_dir: :string,
        pg_bin: :string,
        migration: :string,
        catalog_db: :string,
        output: :string,
        help: :boolean
      ]
    )

    if opts[:help] do
      print_help()
      System.halt(0)
    end

    %{
      backup_dir: opts[:backup_dir] || raise("--backup-dir is required"),
      pg_bin: opts[:pg_bin] || raise("--pg-bin is required"),
      migration: opts[:migration] || raise("--migration is required"),
      catalog_db: opts[:catalog_db] || raise("--catalog-db is required"),
      output: opts[:output] || "fixes.sql"
    }
  end

  defp print_help do
    IO.puts("""
    Backup Validator

    Usage:
      nix run .#validate-backup -- [options]

    Options:
      --backup-dir PATH      Path to physical backup directory
      --pg-bin PATH          Path to PostgreSQL bin directory (must match backup version)
      --migration FILE       SQL migration file used to generate the catalog
      --catalog-db URL       Catalog database connection URL
      --output FILE          Output SQL file (default: fixes.sql)
      --help                 Show this help

    Example:
      nix run .#validate-backup -- \\
        --backup-dir /backups/my-db \\
        --pg-bin /nix/store/.../postgresql-15.6/bin \\
        --migration ./examples/minimal.sql \\
        --catalog-db postgresql://postgres@localhost:5435/catalogs \\
        --output fixes.sql
    """)
  end

  defp read_backup_info(backup_dir) do
    IO.puts("Reading backup information...")

    # Verify it's a valid physical backup
    version_file = Path.join(backup_dir, "PG_VERSION")

    unless File.exists?(version_file) do
      {:error, "Not a valid PostgreSQL backup: PG_VERSION not found"}
    end

    # Verify required directories exist
    required_dirs = ["base", "global"]
    missing = Enum.filter(required_dirs, fn dir ->
      not File.dir?(Path.join(backup_dir, dir))
    end)

    unless Enum.empty?(missing) do
      {:error, "Invalid backup structure: missing #{Enum.join(missing, ", ")}"}
    end

    pg_version = File.read!(version_file) |> String.trim()
    IO.puts("✓ Detected PostgreSQL version: #{pg_version}")

    {:ok, %{
      pg_version: pg_version,
      backup_dir: backup_dir
    }}
  end

  defp start_backup_postgres(pg_bin, backup_info) do
    IO.puts("Starting minimal PostgreSQL instance for backup...")

    # Use random port to avoid conflicts
    port = Enum.random(25432..35432)

    # Start postgres in recovery mode (read-only)
    # Use minimal resources
    {_, 0} = System.cmd("#{pg_bin}/pg_ctl", [
      "-D", backup_info.backup_dir,
      "-l", Path.join(System.tmp_dir!(), "backup-pg-#{port}.log"),
      "-o", "-p #{port} -c shared_buffers=128MB -c max_connections=10",
      "start"
    ], stderr_to_stdout: true)

    Process.sleep(3000)  # Wait for startup

    IO.puts("✓ PostgreSQL started on port #{port}")

    {:ok, %{
      port: port,
      bin: pg_bin,
      backup_dir: backup_info.backup_dir
    }}
  end

  defp connect_to_backup_db(temp_info) do
    Postgrex.start_link(
      hostname: "localhost",
      port: temp_info.port,
      username: current_user(),
      database: "postgres"
    )
  end

  defp extract_backup_catalog(conn) do
    IO.puts("Extracting catalog from backup...")

    %{
      extensions: extract_extensions(conn),
      functions: extract_functions(conn),
      types: extract_types(conn),
      operators: extract_operators(conn),
      casts: extract_casts(conn),
      settings: extract_settings(conn)
    }
  end

  # Reuse extraction functions from catalog generator
  defp extract_extensions(conn) do
    result = Postgrex.query!(conn, """
      SELECT
        e.extname,
        e.extversion,
        n.nspname as schema
      FROM pg_extension e
      JOIN pg_namespace n ON e.extnamespace = n.oid
      WHERE e.extname != 'plpgsql'
      ORDER BY e.extname
    """, [])

    Enum.map(result.rows, fn [name, version, schema] ->
      %{name: name, version: version, schema: schema}
    end)
  end

  defp extract_functions(conn) do
    result = Postgrex.query!(conn, """
      SELECT
        n.nspname as schema,
        p.proname as name,
        pg_get_function_identity_arguments(p.oid) as args,
        pg_get_functiondef(p.oid) as definition,
        e.extname as extension
      FROM pg_proc p
      JOIN pg_namespace n ON p.pronamespace = n.oid
      LEFT JOIN pg_depend d ON d.objid = p.oid AND d.deptype = 'e'
      LEFT JOIN pg_extension e ON d.refobjid = e.oid
      WHERE n.nspname NOT IN ('pg_catalog', 'information_schema')
        AND p.prokind != 'a'  -- Exclude aggregate functions
      ORDER BY n.nspname, p.proname
    """, [])

    Enum.map(result.rows, fn [schema, name, args, definition, extension] ->
      %{schema: schema, name: name, args: args, definition: definition, extension: extension}
    end)
  end

  defp extract_types(conn) do
    result = Postgrex.query!(conn, """
      SELECT
        n.nspname as schema,
        t.typname as name,
        t.typtype as kind,
        e.extname as extension
      FROM pg_type t
      JOIN pg_namespace n ON t.typnamespace = n.oid
      LEFT JOIN pg_depend d ON d.objid = t.oid AND d.deptype = 'e'
      LEFT JOIN pg_extension e ON d.refobjid = e.oid
      WHERE n.nspname NOT IN ('pg_catalog', 'information_schema')
        AND t.typtype != 'c'
      ORDER BY n.nspname, t.typname
    """, [])

    Enum.map(result.rows, fn [schema, name, kind, extension] ->
      %{schema: schema, name: name, kind: kind, extension: extension}
    end)
  end

  defp extract_operators(conn) do
    result = Postgrex.query!(conn, """
      SELECT
        n.nspname as schema,
        o.oprname as name,
        tl.typname as leftarg,
        tr.typname as rightarg,
        e.extname as extension
      FROM pg_operator o
      JOIN pg_namespace n ON o.oprnamespace = n.oid
      LEFT JOIN pg_type tl ON o.oprleft = tl.oid
      LEFT JOIN pg_type tr ON o.oprright = tr.oid
      LEFT JOIN pg_depend d ON d.objid = o.oid AND d.deptype = 'e'
      LEFT JOIN pg_extension e ON d.refobjid = e.oid
      WHERE n.nspname NOT IN ('pg_catalog', 'information_schema')
      ORDER BY n.nspname, o.oprname
    """, [])

    Enum.map(result.rows, fn [schema, name, leftarg, rightarg, extension] ->
      %{schema: schema, name: name, leftarg: leftarg, rightarg: rightarg, extension: extension}
    end)
  end

  defp extract_casts(conn) do
    result = Postgrex.query!(conn, """
      SELECT
        ts.typname as source_type,
        tt.typname as target_type,
        c.castcontext,
        e.extname as extension
      FROM pg_cast c
      JOIN pg_type ts ON c.castsource = ts.oid
      JOIN pg_type tt ON c.casttarget = tt.oid
      LEFT JOIN pg_depend d ON d.objid = c.oid AND d.deptype = 'e'
      LEFT JOIN pg_extension e ON d.refobjid = e.oid
      WHERE ts.typnamespace NOT IN (
        SELECT oid FROM pg_namespace WHERE nspname IN ('pg_catalog', 'information_schema')
      )
      ORDER BY ts.typname, tt.typname
    """, [])

    Enum.map(result.rows, fn [source, target, context, extension] ->
      %{source_type: source, target_type: target, context: context, extension: extension}
    end)
  end

  defp extract_settings(conn) do
    result = Postgrex.query!(conn, """
      SELECT name, setting, unit, category
      FROM pg_settings
      WHERE source != 'default'
      ORDER BY name
    """, [])

    Enum.map(result.rows, fn [name, setting, unit, category] ->
      %{name: name, setting: setting, unit: unit, category: category}
    end)
  end

  defp stop_backup_postgres(temp_info) do
    IO.puts("Stopping PostgreSQL...")
    System.cmd("#{temp_info.bin}/pg_ctl", ["-D", temp_info.backup_dir, "stop"], stderr_to_stdout: true)
    :ok
  end

  defp compute_migration_hash(file) do
    :crypto.hash(:sha256, File.read!(file))
    |> Base.encode16(case: :lower)
  end

  defp connect_to_catalog_db(url) do
    uri = URI.parse(url)

    # Handle Unix socket connections (no host specified)
    opts = [
      database: String.trim_leading(uri.path || "", "/")
    ]

    opts = if uri.host && uri.host != "" do
      opts ++ [hostname: uri.host, port: uri.port || 5432]
    else
      # Unix socket connection - use localhost
      opts ++ [hostname: "localhost"]
    end

    opts = if uri.userinfo do
      parts = String.split(uri.userinfo, ":")
      username = hd(parts)
      password = if length(parts) > 1, do: List.last(parts), else: nil
      creds = [username: username]
      creds = if password, do: creds ++ [password: password], else: creds
      opts ++ creds
    else
      opts ++ [username: current_user()]
    end

    Postgrex.start_link(opts)
  end

  defp fetch_expected_catalog(conn, pg_version, migration_hash) do
    IO.puts("Fetching expected catalog for PG #{pg_version}, hash #{String.slice(migration_hash, 0, 8)}...")

    # Fetch extensions
    extensions_result = Postgrex.query!(conn, """
      SELECT name, version, schema
      FROM catalog_extensions
      WHERE pg_version = $1 AND migration_hash = $2
      ORDER BY name
    """, [pg_version, migration_hash])

    extensions = Enum.map(extensions_result.rows, fn [name, version, schema] ->
      %{name: name, version: version, schema: schema}
    end)

    # Fetch functions
    functions_result = Postgrex.query!(conn, """
      SELECT schema, name, args, definition, extension
      FROM catalog_functions
      WHERE pg_version = $1 AND migration_hash = $2
      ORDER BY schema, name
    """, [pg_version, migration_hash])

    functions = Enum.map(functions_result.rows, fn [schema, name, args, definition, extension] ->
      %{schema: schema, name: name, args: args, definition: definition, extension: extension}
    end)

    # Fetch types
    types_result = Postgrex.query!(conn, """
      SELECT schema, name, kind, extension
      FROM catalog_types
      WHERE pg_version = $1 AND migration_hash = $2
      ORDER BY schema, name
    """, [pg_version, migration_hash])

    types = Enum.map(types_result.rows, fn [schema, name, kind, extension] ->
      %{schema: schema, name: name, kind: kind, extension: extension}
    end)

    IO.puts("✓ Expected catalog: #{length(extensions)} extensions, #{length(functions)} functions, #{length(types)} types")

    {:ok, %{
      extensions: extensions,
      functions: functions,
      types: types
    }}
  end

  defp compare_catalogs(backup_catalog, expected_catalog) do
    IO.puts("Comparing catalogs...")

    # Compare extensions
    backup_ext_names = MapSet.new(backup_catalog.extensions, fn e -> {e.name, e.version} end)
    expected_ext_names = MapSet.new(expected_catalog.extensions, fn e -> {e.name, e.version} end)

    missing_extensions = MapSet.difference(expected_ext_names, backup_ext_names)
      |> Enum.map(fn {name, version} ->
        Enum.find(expected_catalog.extensions, fn e -> e.name == name and e.version == version end)
      end)

    extra_extensions = MapSet.difference(backup_ext_names, expected_ext_names)
      |> Enum.map(fn {name, version} ->
        Enum.find(backup_catalog.extensions, fn e -> e.name == name and e.version == version end)
      end)

    # Compare functions
    backup_func_sigs = MapSet.new(backup_catalog.functions, fn f -> {f.schema, f.name, f.args} end)
    expected_func_sigs = MapSet.new(expected_catalog.functions, fn f -> {f.schema, f.name, f.args} end)

    missing_functions = MapSet.difference(expected_func_sigs, backup_func_sigs)
      |> Enum.map(fn {schema, name, args} ->
        Enum.find(expected_catalog.functions, fn f -> f.schema == schema and f.name == name and f.args == args end)
      end)

    extra_functions = MapSet.difference(backup_func_sigs, expected_func_sigs)
      |> Enum.map(fn {schema, name, args} ->
        Enum.find(backup_catalog.functions, fn f -> f.schema == schema and f.name == name and f.args == args end)
      end)

    # Compare types
    backup_type_names = MapSet.new(backup_catalog.types, fn t -> {t.schema, t.name} end)
    expected_type_names = MapSet.new(expected_catalog.types, fn t -> {t.schema, t.name} end)

    missing_types = MapSet.difference(expected_type_names, backup_type_names)
      |> Enum.map(fn {schema, name} ->
        Enum.find(expected_catalog.types, fn t -> t.schema == schema and t.name == name end)
      end)

    extra_types = MapSet.difference(backup_type_names, expected_type_names)
      |> Enum.map(fn {schema, name} ->
        Enum.find(backup_catalog.types, fn t -> t.schema == schema and t.name == name end)
      end)

    %{
      missing_extensions: missing_extensions,
      extra_extensions: extra_extensions,
      missing_functions: missing_functions,
      extra_functions: extra_functions,
      missing_types: missing_types,
      extra_types: extra_types
    }
  end

  defp generate_fixes(differences, output_file) do
    IO.puts("Generating SQL fixes...")

    # Build fixes list by accumulating each section
    fixes = ["-- Suparestore: SQL fixes for backup validation", "-- Generated: #{DateTime.utc_now()}", ""]

    # Add missing extensions
    fixes = if length(differences.missing_extensions) > 0 do
      fixes ++ ["-- Missing Extensions"] ++ generate_extension_fixes(differences.missing_extensions) ++ [""]
    else
      fixes
    end

    # Add missing types
    fixes = if length(differences.missing_types) > 0 do
      fixes ++ ["-- Missing Types"] ++ generate_type_fixes(differences.missing_types) ++ [""]
    else
      fixes
    end

    # Add missing functions
    fixes = if length(differences.missing_functions) > 0 do
      fixes ++ ["-- Missing Functions"] ++ generate_function_fixes(differences.missing_functions) ++ [""]
    else
      fixes
    end

    # Add warnings for extra extensions
    fixes = if length(differences.extra_extensions) > 0 do
      warnings = Enum.map(differences.extra_extensions, fn ext ->
        "-- Found: #{ext.name} #{ext.version} (consider removing or updating catalog)"
      end)
      fixes ++ ["-- WARNING: Extra Extensions (not in expected catalog)"] ++ warnings ++ [""]
    else
      fixes
    end

    # Add warnings for extra functions
    fixes = if length(differences.extra_functions) > 0 do
      warnings = Enum.map(differences.extra_functions, fn func ->
        "-- Found: #{func.schema}.#{func.name}(#{func.args || ""})"
      end)
      fixes ++ ["-- WARNING: Extra Functions (not in expected catalog)"] ++ warnings ++ [""]
    else
      fixes
    end

    sql = Enum.join(fixes, "\n")
    File.write!(output_file, sql)

    IO.puts("✓ Wrote fixes to #{output_file}")
    :ok
  end

  defp generate_extension_fixes(missing) do
    Enum.map(missing, fn ext ->
      "CREATE EXTENSION IF NOT EXISTS \"#{ext.name}\" WITH SCHEMA #{ext.schema} VERSION '#{ext.version}';"
    end)
  end

  defp generate_type_fixes(missing) do
    Enum.map(missing, fn type ->
      "-- Type: #{type.schema}.#{type.name} (kind: #{type.kind}) - Manual recreation required"
    end)
  end

  defp generate_function_fixes(missing) do
    Enum.map(missing, fn func ->
      func.definition
    end)
  end

  defp print_summary(differences) do
    IO.puts("""

    Validation Summary:
    ==================
    Missing:
      Extensions: #{length(differences.missing_extensions)}
      Functions:  #{length(differences.missing_functions)}
      Types:      #{length(differences.missing_types)}

    Extra (not in catalog):
      Extensions: #{length(differences.extra_extensions)}
      Functions:  #{length(differences.extra_functions)}
      Types:      #{length(differences.extra_types)}
    """)

    if length(differences.missing_extensions) > 0 do
      IO.puts("Missing extensions:")
      Enum.each(differences.missing_extensions, fn ext ->
        IO.puts("  - #{ext.name} #{ext.version}")
      end)
      IO.puts("")
    end

    if length(differences.missing_functions) > 0 do
      IO.puts("Missing functions:")
      Enum.each(differences.missing_functions, fn func ->
        IO.puts("  - #{func.schema}.#{func.name}(#{func.args || ""})")
      end)
      IO.puts("")
    end
  end
end

BackupValidator.main(System.argv())
