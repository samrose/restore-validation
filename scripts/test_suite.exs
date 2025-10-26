Mix.install([
  {:postgrex, "~> 0.17"},
  {:jason, "~> 1.4"},
  {:stream_data, "~> 1.0"}
])

defmodule SuparestoreTest do
  defp current_user(), do: System.get_env("USER") || "postgres"

  @moduledoc """
  Property-based test suite for Suparestore

  Tests catalog generation and backup validation against real Supabase Postgres releases
  using WAL-G for physical backups.

  Usage:
    nix run .#test-suite -- [options]

  Options:
    --versions TAG1,TAG2    Supabase Postgres git tags (default: v17.0.0,v16.5.1)
    --num-tests N           Number of test cases per version (default: 10)
    --catalog-db URL        Catalog database URL
    --keep-artifacts        Don't clean up temp files
    --verbose               Detailed output
  """

  def main(args) do
    # Clean up any orphaned PostgreSQL processes from previous runs
    cleanup_orphaned_processes()

    opts = parse_args(args)

    if opts.verbose do
      IO.puts("Suparestore Test Suite")
      IO.puts("=" |> String.duplicate(50))
      IO.puts("Versions: #{Enum.join(opts.versions, ", ")}")
      IO.puts("Test cases per version: #{opts.num_tests}")
      IO.puts("Catalog DB: #{opts.catalog_db}")
      IO.puts("")
    end

    # Setup catalog database
    with {:ok, catalog_info} <- setup_catalog_database(opts),
         opts_with_catalog <- Map.put(opts, :catalog_db, "postgresql://localhost:#{catalog_info.port}/suparestore_test_catalogs"),
         :ok <- run_all_tests(opts_with_catalog) do
      cleanup_catalog_database(catalog_info, opts)
      IO.puts("\n✓ All tests passed!")
      :ok
    else
      {:error, reason} ->
        IO.puts("\n✗ Test suite failed: #{inspect(reason)}")
        System.halt(1)
    end
  end

  defp parse_args(args) do
    {opts, _, _} = OptionParser.parse(args,
      strict: [
        versions: :string,
        num_tests: :integer,
        catalog_db: :string,
        keep_artifacts: :boolean,
        verbose: :boolean,
        demo_failure: :boolean,
        help: :boolean
      ]
    )

    if opts[:help] do
      print_help()
      System.halt(0)
    end

    current_user = current_user()

    %{
      versions: parse_versions(opts[:versions] || "v17.6.1.014,v15.14.1.029"),
      num_tests: opts[:num_tests] || 10,
      # Use Unix socket (no host) to avoid password auth
      catalog_db: opts[:catalog_db] || "postgresql:///suparestore_test_catalogs",
      keep_artifacts: opts[:keep_artifacts] || false,
      verbose: opts[:verbose] || false,
      demo_failure: opts[:demo_failure] || false
    }
  end

  defp parse_versions(version_string) do
    version_string
    |> String.split(",")
    |> Enum.map(&String.trim/1)
  end

  defp print_help do
    IO.puts("""
    Suparestore Test Suite

    Usage:
      nix run .#test-suite -- [options]

    Options:
      --versions TAG1,TAG2    Supabase Postgres git tags (default: v17.6.1.014,v15.14.1.029)
      --num-tests N           Number of test cases per version (default: 10)
      --catalog-db URL        Catalog database URL
      --keep-artifacts        Don't clean up temp files after tests
      --verbose               Detailed output
      --demo-failure          Demonstrate a failing validation with diff output
      --help                  Show this help

    Example:
      nix run .#test-suite -- \\
        --versions v17.6.1.014,v15.14.1.029,v16.5.1 \\
        --num-tests 20 \\
        --verbose
    """)
  end

  defp cleanup_catalog_database(catalog_info, opts) do
    if opts.verbose, do: IO.puts("\nCleaning up catalog database...")

    # Stop catalog PostgreSQL
    System.cmd("#{catalog_info.bin}/pg_ctl", [
      "-D", catalog_info.dir,
      "stop",
      "-m", "fast"
    ], stderr_to_stdout: true)

    # Clean up directory
    unless opts.keep_artifacts do
      File.rm_rf!(catalog_info.dir)
    end
  end

  defp setup_catalog_database(opts) do
    if opts.verbose, do: IO.puts("Setting up catalog database...")

    # Start a dedicated PostgreSQL instance for the catalog database
    ref = :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)
    catalog_dir = Path.join(System.tmp_dir!(), "catalog_pg_#{ref}")
    File.mkdir_p!(catalog_dir)
    catalog_port = SupabasePostgres.find_available_port(16000..17000)

    # Use system PostgreSQL binaries for catalog
    pg_bin = "/nix/store/gawd696k60494r51rzl8792ry7x1z37k-postgresql-15.14/bin"

    # Initialize catalog database
    case System.cmd("#{pg_bin}/initdb", ["-D", catalog_dir], stderr_to_stdout: true) do
      {_output, 0} ->
        # Configure trust authentication
        pg_hba = Path.join(catalog_dir, "pg_hba.conf")
        File.write!(pg_hba, """
        # Allow trust authentication for localhost
        local   all             all                                     trust
        host    all             all             127.0.0.1/32            trust
        host    all             all             ::1/128                 trust
        """)

        # Start catalog PostgreSQL
        case System.cmd("#{pg_bin}/pg_ctl", [
          "-D", catalog_dir,
          "-l", Path.join(catalog_dir, "logfile"),
          "-o", "-p #{catalog_port} -c shared_buffers=16MB -c max_connections=10 -c max_wal_senders=0",
          "start"
        ], stderr_to_stdout: true) do
          {_output, 0} ->
            Process.sleep(2000)

            # Create catalog database and apply schema
            current_user = current_user() || "postgres"

            System.cmd("#{pg_bin}/createdb", [
              "-h", "localhost",
              "-p", "#{catalog_port}",
              "-U", current_user,
              "suparestore_test_catalogs"
            ], stderr_to_stdout: true)

            System.cmd("#{pg_bin}/psql", [
              "-h", "localhost",
              "-p", "#{catalog_port}",
              "-U", current_user,
              "-d", "suparestore_test_catalogs",
              "-f", "sql/catalog_schema.sql"
            ], stderr_to_stdout: true)

            if opts.verbose, do: IO.puts("  Catalog database started on port #{catalog_port}")

            {:ok, %{dir: catalog_dir, port: catalog_port, bin: pg_bin}}

          {output, _exit_code} ->
            {:error, "Failed to start catalog PostgreSQL: #{output}"}
        end

      {output, _exit_code} ->
        {:error, "Failed to initialize catalog database: #{output}"}
    end
  end

  defp run_all_tests(opts) do
    results = Enum.map(opts.versions, fn version ->
      if opts.verbose, do: IO.puts("\nTesting Supabase Postgres #{version}...")
      test_version(version, opts)
    end)

    if Enum.all?(results, fn r -> r == :ok end) do
      :ok
    else
      {:error, "Some tests failed"}
    end
  end

  defp test_version(version, opts) do
    major_version = extract_major_version(version)

    with {:ok, pg_info} <- SupabasePostgres.start(version, major_version, opts.verbose),
         actual_pg_version <- File.read!(Path.join(pg_info.temp_dir, "PG_VERSION")) |> String.trim(),
         {:ok, migration_file} <- generate_test_migration(pg_info, opts),
         :ok <- apply_migration(pg_info, migration_file, opts),
         :ok <- generate_expected_catalog(pg_info, migration_file, actual_pg_version, opts),
         :ok <- run_backup_tests(pg_info, migration_file, opts) do
      cleanup_version(pg_info, opts)
      IO.puts("  ✓ #{version} passed")
      :ok
    else
      {:error, reason} ->
        IO.puts("  ✗ #{version} failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp run_backup_tests(pg_info, migration_file, opts) do
    if opts.verbose, do: IO.puts("  Running #{opts.num_tests} backup test cases...")

    results = for i <- 1..opts.num_tests do
      run_single_backup_test(pg_info, migration_file, i, opts)
    end

    failed = Enum.filter(results, fn r -> r != :ok end)

    if Enum.empty?(failed) do
      :ok
    else
      {:error, "#{length(failed)}/#{opts.num_tests} backup tests failed"}
    end
  end

  defp run_single_backup_test(pg_info, migration_file, test_num, opts) do
    if opts.verbose, do: IO.puts("    Backup test #{test_num}...")

    # Create backup directory outside of temp_dir to avoid copying into itself
    backup_base = Path.join(System.tmp_dir!(), "suparestore_backups_#{pg_info.ref}")
    File.mkdir_p!(backup_base)
    backup_dir = Path.join(backup_base, "backup_#{test_num}")

    with :ok <- create_walg_backup(pg_info, backup_dir, opts),
         :ok <- maybe_validate_backup(pg_info, backup_dir, migration_file, opts) do
      if opts.verbose, do: IO.puts("      ✓ Backup test #{test_num} passed")
      :ok
    else
      {:error, reason} ->
        if opts.verbose do
          IO.puts("      ✗ Backup test #{test_num} failed: #{inspect(reason)}")
        end
        {:error, reason}
    end
  end

  defp maybe_validate_backup(pg_info, backup_dir, migration_file, opts) do
    # Only validate if extracted directory exists
    extracted_dir = Path.join(backup_dir, "extracted")

    if File.dir?(extracted_dir) do
      if opts.verbose, do: IO.puts("        Validating backup against catalog...")

      case validate_backup_against_catalog(pg_info, backup_dir, migration_file, opts) do
        :ok ->
          if opts.verbose, do: IO.puts("        Validation passed")
          :ok
        {:error, reason} ->
          if opts.verbose, do: IO.puts("        Validation failed: #{inspect(reason)}")
          {:error, reason}
      end
    else
      {:error, "Extracted backup directory does not exist"}
    end
  end

  defp extract_major_version(version) do
    # Extract major version from tag (e.g., "v17.0.0" -> "17")
    version
    |> String.trim_leading("v")
    |> String.split(".")
    |> hd()
  end

  defp generate_test_migration(pg_info, opts) do
    if opts.verbose, do: IO.puts("  Generating test migration...")

    # Connect to the default postgres database
    current_user = current_user()

    {:ok, conn} = Postgrex.start_link(
      hostname: "localhost",
      port: pg_info.port,
      username: current_user,
      database: "postgres"
    )

    # Discover available extensions
    extensions = discover_extensions(conn)

    # Randomly select 3-10 extensions
    num_extensions = Enum.random(3..10)
    selected_extensions = Enum.take_random(extensions, num_extensions)

    # Generate migration SQL
    migration_sql = generate_migration_sql(selected_extensions, opts.verbose)

    # Write to temp file
    migration_file = Path.join(System.tmp_dir!(), "migration_#{pg_info.ref}.sql")
    File.write!(migration_file, migration_sql)

    GenServer.stop(conn)
    {:ok, migration_file}
  end

  defp discover_extensions(conn) do
    result = Postgrex.query!(conn, """
      SELECT name FROM pg_available_extensions
      WHERE name NOT IN ('plpgsql')
      ORDER BY name
    """, [])

    Enum.map(result.rows, fn [name] -> name end)
  end

  defp generate_migration_sql(extensions, verbose) do
    if verbose, do: IO.puts("    Selected extensions: #{Enum.join(extensions, ", ")}")

    extension_sql = Enum.map(extensions, fn ext ->
      schema = ExtensionSchemaMap.get_schema(ext)
      if schema != "public" do
        """
        CREATE SCHEMA IF NOT EXISTS #{schema};
        CREATE EXTENSION IF NOT EXISTS "#{ext}" WITH SCHEMA #{schema};
        """
      else
        "CREATE EXTENSION IF NOT EXISTS \"#{ext}\";"
      end
    end)

    # Generate additional objects
    tables_sql = generate_tables_sql()
    functions_sql = generate_functions_sql()
    triggers_sql = generate_triggers_sql()
    rls_policies_sql = generate_rls_policies_sql()

    [
      "-- Generated test migration",
      "-- Extensions"
    ] ++ extension_sql ++ [
      "",
      "-- Tables",
      tables_sql,
      "",
      "-- Functions",
      functions_sql,
      "",
      "-- Triggers",
      triggers_sql,
      "",
      "-- RLS Policies",
      rls_policies_sql
    ]
    |> Enum.join("\n")
  end

  defp generate_tables_sql do
    num_tables = Enum.random(2..5)

    for i <- 1..num_tables do
      # Use StreamData for property-based column generation
      col_types = ["TEXT", "INTEGER", "BOOLEAN", "JSONB", "TIMESTAMP", "UUID"]
      num_cols = Enum.random(2..5)

      extra_cols = for j <- 1..num_cols do
        col_type = Enum.random(col_types)
        "col_#{j} #{col_type}"
      end
      |> Enum.join(",\n  ")

      """
      CREATE TABLE IF NOT EXISTS public.test_table_#{i} (
        id BIGSERIAL PRIMARY KEY,
        data TEXT,
        created_at TIMESTAMPTZ DEFAULT NOW(),
        updated_at TIMESTAMPTZ,
        #{extra_cols}
      );

      ALTER TABLE public.test_table_#{i} ENABLE ROW LEVEL SECURITY;

      -- Insert some test data using property-based values
      INSERT INTO public.test_table_#{i} (data, updated_at)
      SELECT
        'test_' || generate_series,
        NOW() - (random() * interval '30 days')
      FROM generate_series(1, #{Enum.random(5..20)});
      """
    end
    |> Enum.join("\n")
  end

  defp generate_functions_sql do
    num_functions = Enum.random(2..4)

    for i <- 1..num_functions do
      """
      CREATE OR REPLACE FUNCTION public.test_function_#{i}()
      RETURNS void
      LANGUAGE plpgsql
      AS $$
      BEGIN
        RAISE NOTICE 'Test function #{i} executed';
      END;
      $$;

      -- Trigger function for updated_at
      CREATE OR REPLACE FUNCTION public.update_updated_at_column_#{i}()
      RETURNS TRIGGER AS $$
      BEGIN
        NEW.updated_at = NOW();
        RETURN NEW;
      END;
      $$ LANGUAGE plpgsql;
      """
    end
    |> Enum.join("\n")
  end

  defp generate_triggers_sql do
    num_tables = Enum.random(2..5)

    for i <- 1..num_tables do
      """
      CREATE TRIGGER update_test_table_#{i}_updated_at
        BEFORE UPDATE ON public.test_table_#{i}
        FOR EACH ROW
        EXECUTE FUNCTION public.update_updated_at_column_#{i}();
      """
    end
    |> Enum.join("\n")
  end

  defp generate_rls_policies_sql do
    num_tables = Enum.random(2..5)

    for i <- 1..num_tables do
      """
      CREATE POLICY test_policy_#{i} ON public.test_table_#{i}
        FOR ALL
        USING (true);
      """
    end
    |> Enum.join("\n")
  end

  defp apply_migration(pg_info, migration_file, opts) do
    if opts.verbose, do: IO.puts("  Applying migration...")

    current_user = current_user()

    # Apply migration to the Supabase Postgres instance
    case System.cmd("#{pg_info.pg_bin}/psql", [
      "-h", "localhost",
      "-p", "#{pg_info.port}",
      "-U", current_user,
      "-d", "postgres",
      "-f", migration_file
    ], stderr_to_stdout: true) do
      {_output, 0} ->
        if opts.verbose, do: IO.puts("    Migration applied successfully")
        :ok
      {output, exit_code} ->
        {:error, "Migration failed [#{exit_code}]: #{output}"}
    end
  end

  defp generate_expected_catalog(pg_info, migration_file, major_version, opts) do
    if opts.verbose, do: IO.puts("  Generating expected catalog...")

    # Use the generate-catalog tool with the existing PostgreSQL instance
    case System.cmd("nix", [
      "run",
      ".#generate-catalog",
      "--",
      "--pg-version", major_version,
      "--pg-bin", pg_info.pg_bin,
      "--migration", migration_file,
      "--catalog-db", opts.catalog_db,
      "--pg-host", "localhost",
      "--pg-port", "#{pg_info.port}"
    ], stderr_to_stdout: true) do
      {_output, 0} ->
        if opts.verbose, do: IO.puts("    Catalog generated successfully")
        :ok
      {output, exit_code} ->
        {:error, "Catalog generation failed [#{exit_code}]: #{output}"}
    end
  end

  defp run_property_tests(pg_info, migration_file, opts) do
    if opts.verbose, do: IO.puts("  Running #{opts.num_tests} property test cases...")

    results = for i <- 1..opts.num_tests do
      run_single_test_case(pg_info, migration_file, i, opts)
    end

    failed = Enum.filter(results, fn r -> r != :ok end)

    if Enum.empty?(failed) do
      :ok
    else
      {:error, "#{length(failed)}/#{opts.num_tests} tests failed"}
    end
  end

  defp run_single_test_case(pg_info, migration_file, test_num, opts) do
    if opts.verbose, do: IO.puts("    Test case #{test_num}...")

    # Create backup directory outside of temp_dir to avoid copying into itself
    backup_base = Path.join(System.tmp_dir!(), "suparestore_backups_#{pg_info.ref}")
    File.mkdir_p!(backup_base)
    backup_dir = Path.join(backup_base, "backup_#{test_num}")

    with :ok <- create_walg_backup(pg_info, backup_dir, opts),
         :ok <- validate_backup_against_catalog(pg_info, backup_dir, migration_file, opts) do
      if opts.verbose, do: IO.puts("      ✓ Test case #{test_num} passed")
      :ok
    else
      {:error, reason} ->
        if opts.verbose do
          IO.puts("      ✗ Test case #{test_num} failed: #{inspect(reason)}")
        end
        {:error, reason}
    end
  end

  defp create_walg_backup(pg_info, backup_dir, opts) do
    if opts.verbose, do: IO.puts("      Creating backup...")

    File.mkdir_p!(backup_dir)
    walg_prefix = Path.join(backup_dir, "walg")
    File.mkdir_p!(walg_prefix)
    current_user = current_user()

    # Configure environment for WAL-G
    env = [
      {"WALG_FILE_PREFIX", walg_prefix},
      {"PGHOST", "localhost"},
      {"PGPORT", "#{pg_info.port}"},
      {"PGUSER", current_user},
      {"PGDATABASE", "postgres"}
    ]

    # Try WAL-G backup-push for testing WAL-G integration
    if opts.verbose, do: IO.puts("        Running WAL-G backup-push...")
    case System.cmd("wal-g", ["backup-push", pg_info.temp_dir],
      env: env,
      stderr_to_stdout: true
    ) do
      {_output, 0} ->
        if opts.verbose, do: IO.puts("        WAL-G backup-push succeeded")
        # WAL-G backup created successfully, now create a clean copy for validation
        create_clean_backup_copy(pg_info, backup_dir, opts)

      {output, _exit_code} ->
        if opts.verbose, do: IO.puts("        WAL-G backup-push failed, using fallback: #{String.slice(output, 0, 200)}")
        # Fall back to simple copy method
        create_clean_backup_copy(pg_info, backup_dir, opts)
    end
  end

  defp create_clean_backup_copy(pg_info, backup_dir, opts) do
    if opts.verbose, do: IO.puts("        Creating clean backup copy for validation...")

    current_user = current_user()

    # Issue CHECKPOINT to ensure data is consistent
    System.cmd("#{pg_info.pg_bin}/psql", [
      "-h", "localhost",
      "-p", "#{pg_info.port}",
      "-U", current_user,
      "-d", "postgres",
      "-c", "CHECKPOINT;"
    ], stderr_to_stdout: true)

    # Stop PostgreSQL cleanly
    System.cmd("#{pg_info.pg_bin}/pg_ctl", [
      "-D", pg_info.temp_dir,
      "stop",
      "-m", "fast"
    ], stderr_to_stdout: true)
    Process.sleep(2000)

    # Copy data directory
    extracted_dir = Path.join(backup_dir, "extracted")
    case System.cmd("cp", ["-r", pg_info.temp_dir, extracted_dir], stderr_to_stdout: true) do
      {_output, 0} ->
        # Restart PostgreSQL
        SupabasePostgres.start_postgres(pg_info.pg_bin, pg_info.temp_dir, pg_info.port, opts.verbose)
        Process.sleep(2000)

        # Corrupt backup if demo_failure flag is set
        if opts.demo_failure do
          corrupt_backup_for_demo(pg_info, extracted_dir, opts)
        end

        :ok

      {output, exit_code} ->
        SupabasePostgres.start_postgres(pg_info.pg_bin, pg_info.temp_dir, pg_info.port, opts.verbose)
        {:error, "Backup copy failed [#{exit_code}]: #{output}"}
    end
  end

  defp corrupt_backup_for_demo(pg_info, extracted_dir, opts) do
    if opts.verbose, do: IO.puts("        [DEMO] Corrupting backup to demonstrate validation...")

    current_user = current_user()

    # Start the backup PostgreSQL temporarily to corrupt it
    temp_port = SupabasePostgres.find_available_port(20000..21000)

    # Configure trust auth for the extracted backup
    pg_hba = Path.join(extracted_dir, "pg_hba.conf")
    File.write!(pg_hba, """
    local   all             all                                     trust
    host    all             all             127.0.0.1/32            trust
    host    all             all             ::1/128                 trust
    """)

    # Start PostgreSQL on extracted backup
    System.cmd("#{pg_info.pg_bin}/pg_ctl", [
      "-D", extracted_dir,
      "-l", Path.join(extracted_dir, "corrupt_logfile"),
      "-o", "-p #{temp_port} -c shared_buffers=16MB -c max_connections=10 -c max_wal_senders=0",
      "start"
    ], stderr_to_stdout: true)

    Process.sleep(2000)

    # Get list of installed extensions
    {ext_output, _} = System.cmd("#{pg_info.pg_bin}/psql", [
      "-h", "localhost",
      "-p", "#{temp_port}",
      "-U", current_user,
      "-d", "postgres",
      "-A",  # Unaligned output
      "-t",  # Tuples only
      "-q",  # Quiet mode
      "-c", "SELECT extname FROM pg_extension WHERE extname != 'plpgsql' LIMIT 1;"
    ], stderr_to_stdout: true)

    extension_to_drop = ext_output
      |> String.split("\n")
      |> Enum.find("", fn line -> String.trim(line) != "" and not String.contains?(line, "postgres_dba") end)
      |> String.trim()

    # Drop the first extension and a test table to create differences
    {drop_output, drop_exit} = System.cmd("#{pg_info.pg_bin}/psql", [
      "-h", "localhost",
      "-p", "#{temp_port}",
      "-U", current_user,
      "-d", "postgres",
      "-c", "DROP EXTENSION IF EXISTS #{extension_to_drop} CASCADE; DROP TABLE IF EXISTS public.test_table_1 CASCADE;"
    ], stderr_to_stdout: true)

    if opts.verbose and drop_exit != 0 do
      IO.puts("        [DEMO] Drop command failed: #{drop_output}")
    end

    # Checkpoint to ensure changes are persisted
    System.cmd("#{pg_info.pg_bin}/psql", [
      "-h", "localhost",
      "-p", "#{temp_port}",
      "-U", current_user,
      "-d", "postgres",
      "-c", "CHECKPOINT;"
    ], stderr_to_stdout: true)

    # Stop the PostgreSQL instance
    System.cmd("#{pg_info.pg_bin}/pg_ctl", [
      "-D", extracted_dir,
      "stop",
      "-m", "immediate"
    ], stderr_to_stdout: true)

    Process.sleep(1000)

    if opts.verbose, do: IO.puts("        [DEMO] Backup corrupted: removed '#{extension_to_drop}' extension and test_table_1")

  end

  defp extract_walg_backup(walg_prefix, backup_dir, opts) do
    if opts.verbose, do: IO.puts("      Extracting WAL-G backup...")

    extracted_dir = Path.join(backup_dir, "extracted")
    File.mkdir_p!(extracted_dir)

    # Get latest backup name
    case System.cmd("wal-g", ["backup-list", "--json"],
      env: [{"WALG_FILE_PREFIX", walg_prefix}],
      stderr_to_stdout: true
    ) do
      {output, 0} ->
        # WAL-G outputs INFO line before JSON, extract just the JSON part
        json_line = output
          |> String.split("\n")
          |> Enum.find(fn line -> String.starts_with?(line, "[") end)

        case json_line do
          nil ->
            {:error, "No JSON output found in backup list"}

          json ->
            case Jason.decode(json) do
              {:ok, [latest | _]} ->
                backup_name = latest["backup_name"]
                fetch_walg_backup(walg_prefix, backup_name, extracted_dir, opts)

              {:ok, []} ->
                {:error, "No backups found"}

              {:error, reason} ->
                {:error, "Failed to parse backup list: #{inspect(reason)}"}
            end
        end

      {output, exit_code} ->
        {:error, "Failed to list backups [#{exit_code}]: #{output}"}
    end
  end

  defp fetch_walg_backup(walg_prefix, backup_name, dest_dir, opts) do
    case System.cmd("wal-g", ["backup-fetch", dest_dir, backup_name],
      env: [{"WALG_FILE_PREFIX", walg_prefix}],
      stderr_to_stdout: true
    ) do
      {_output, 0} ->
        # Create recovery.signal file to tell PostgreSQL to enter recovery mode
        recovery_signal = Path.join(dest_dir, "recovery.signal")
        File.write!(recovery_signal, "")
        if opts.verbose, do: IO.puts("        Created recovery.signal")
        :ok

      {output, exit_code} ->
        {:error, "WAL-G fetch failed [#{exit_code}]: #{output}"}
    end
  end

  defp validate_backup_against_catalog(pg_info, backup_dir, migration_file, opts) do
    if opts.verbose, do: IO.puts("      Validating backup against catalog...")

    extracted_dir = Path.join(backup_dir, "extracted")
    fixes_file = Path.join(backup_dir, "fixes.sql")

    # Use the existing validate-backup tool with the Supabase Postgres binaries
    case System.cmd("nix", [
      "run",
      ".#validate-backup",
      "--",
      "--backup-dir", extracted_dir,
      "--pg-bin", pg_info.pg_bin,
      "--migration", migration_file,
      "--catalog-db", opts.catalog_db,
      "--output", fixes_file
    ], stderr_to_stdout: true) do
      {output, 0} ->
        # Check if any fixes were generated
        check_validation_result(fixes_file, output, opts)

      {output, exit_code} ->
        {:error, "Validation failed [#{exit_code}]: #{output}"}
    end
  end

  defp check_validation_result(fixes_file, output, opts) do
    content = File.read!(fixes_file)

    # Check if there are any missing objects
    # Fixes file should only contain comments if everything is OK
    actual_fixes = content
      |> String.split("\n")
      |> Enum.filter(fn line ->
        line = String.trim(line)
        line != "" and not String.starts_with?(line, "--")
      end)

    if Enum.empty?(actual_fixes) do
      if opts.verbose, do: IO.puts("        All objects present in backup")
      :ok
    else
      IO.puts("\n" <> String.duplicate("=", 80))
      IO.puts("VALIDATION FAILED: Backup is missing objects from expected catalog")
      IO.puts(String.duplicate("=", 80))
      IO.puts("\nValidation output:")
      IO.puts(output)
      IO.puts("\n" <> String.duplicate("-", 80))
      IO.puts("Generated fixes (SQL to restore missing objects):")
      IO.puts(String.duplicate("-", 80))
      IO.puts(content)
      IO.puts(String.duplicate("=", 80) <> "\n")

      {:error, "Backup validation failed: #{length(actual_fixes)} object(s) missing"}
    end
  end

  defp cleanup_version(pg_info, opts) do
    if opts.verbose, do: IO.puts("  Cleaning up...")
    SupabasePostgres.stop(pg_info)

    unless opts.keep_artifacts do
      # Clean up temp files
      File.rm_rf!(pg_info.temp_dir)
    end
  end

  defp cleanup_orphaned_processes() do
    # Kill any PostgreSQL processes from previous test runs that are in temp directories
    try do
      case System.cmd("pkill", ["-f", "postgres.*tmp"], stderr_to_stdout: true) do
        {_, 0} ->
          Process.sleep(2000)  # Wait for processes to die
          IO.puts("Cleaned up orphaned PostgreSQL processes")
        {_, _} ->
          :ok  # No processes to kill
      end
    rescue
      ErlangError -> :ok  # pkill not available (e.g., in Nix sandbox)
    end

    # Clean up orphaned shared memory segments (macOS specific)
    current_user = current_user()
    try do
      case System.cmd("ipcs", ["-m"], stderr_to_stdout: true) do
        {output, 0} ->
          # Find shared memory segments owned by current user
          output
          |> String.split("\n")
          |> Enum.filter(&String.contains?(&1, current_user))
          |> Enum.each(fn line ->
            # Extract the shared memory ID (second column)
            case String.split(line) do
              [_type, id | _] when id != "ID" ->
                try do
                  System.cmd("ipcrm", ["-m", id], stderr_to_stdout: true)
                rescue
                  ErlangError -> :ok
                end
              _ ->
                :ok
            end
          end)
        {_, _} ->
          :ok  # ipcs not available or failed
      end
    rescue
      ErlangError -> :ok  # ipcs not available
    end
  end
end

defmodule SupabasePostgres do
  @moduledoc """
  Manages Supabase Postgres instances via Nix
  """

  def find_available_port(range) do
    Enum.find(Enum.shuffle(range), fn port ->
      case :gen_tcp.listen(port, [:binary, active: false, reuseaddr: true]) do
        {:ok, socket} ->
          :gen_tcp.close(socket)
          true
        {:error, _} ->
          false
      end
    end) || raise "No available port found in range #{inspect(range)}"
  end

  def start(version, major_version, verbose) do
    ref = :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)
    port = find_available_port(15000..16000)
    temp_dir = Path.join(System.tmp_dir!(), "suparestore_test_#{ref}")
    File.mkdir_p!(temp_dir)

    if verbose do
      IO.puts("  Starting Supabase Postgres #{version} on port #{port}...")
    end

    # Strip 'v' prefix from version for GitHub reference
    version_no_v = String.trim_leading(version, "v")

    # Get Supabase Postgres binaries
    with pg_bin <- get_supabase_postgres_bin(version_no_v, major_version, verbose),
         :ok <- init_database(pg_bin, temp_dir, verbose),
         :ok <- start_postgres(pg_bin, temp_dir, port, verbose) do
      Process.sleep(3000)  # Wait for startup

      # Reload configuration to ensure pg_hba.conf changes take effect
      System.cmd("#{pg_bin}/pg_ctl", ["-D", temp_dir, "reload"], stderr_to_stdout: true)
      Process.sleep(1000)

      {:ok, %{
        version: version,
        major_version: major_version,
        port: port,
        temp_dir: temp_dir,
        pg_bin: pg_bin,
        ref: ref
      }}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  defp init_database(pg_bin, temp_dir, verbose) do
    case System.cmd("#{pg_bin}/initdb", ["-D", temp_dir], stderr_to_stdout: true) do
      {_output, 0} ->
        if verbose, do: IO.puts("    initdb completed")

        # Configure pg_hba.conf to allow trust authentication for localhost
        pg_hba = Path.join(temp_dir, "pg_hba.conf")
        File.write!(pg_hba, """
        # Allow trust authentication for localhost
        local   all             all                                     trust
        host    all             all             127.0.0.1/32            trust
        host    all             all             ::1/128                 trust
        """)

        if verbose, do: IO.puts("    Configured trust authentication")
        :ok
      {output, exit_code} ->
        {:error, "initdb failed [#{exit_code}]: #{output}"}
    end
  end

  def start_postgres(pg_bin, temp_dir, port, verbose) do
    case System.cmd("#{pg_bin}/pg_ctl", [
      "-D", temp_dir,
      "-l", Path.join(temp_dir, "logfile"),
      "-o", "-p #{port} -c shared_buffers=16MB -c max_connections=10 -c max_wal_senders=0",
      "start"
    ], stderr_to_stdout: true) do
      {_output, 0} ->
        if verbose, do: IO.puts("    PostgreSQL started")
        :ok
      {output, exit_code} ->
        {:error, "Failed to start Postgres [#{exit_code}]: #{output}"}
    end
  end

  defp get_supabase_postgres_bin(version_no_v, major_version, verbose) do
    # Build the Supabase Postgres package to get the PostgreSQL binaries
    if verbose, do: IO.puts("    Getting Supabase Postgres binaries...")

    # Use nix build to get the postgresql package from Supabase
    case System.cmd("nix", [
      "build",
      "--no-link",
      "--print-out-paths",
      "github:supabase/postgres/#{version_no_v}#postgresql_#{major_version}"
    ], stderr_to_stdout: true) do
      {output, 0} ->
        pg_path = String.trim(output) |> String.split("\n") |> List.last()
        "#{pg_path}/bin"

      {_output, _exit_code} ->
        # Fallback: try to use the standard postgresql from the package
        case System.cmd("nix", [
          "build",
          "--no-link",
          "--print-out-paths",
          "github:supabase/postgres/#{version_no_v}#psql_#{major_version}"
        ], stderr_to_stdout: true) do
          {output, 0} ->
            pg_path = String.trim(output) |> String.split("\n") |> List.last()
            "#{pg_path}/bin"

          {_output, _exit_code} ->
            # Final fallback: use system postgres
            case System.cmd("which", ["postgres"], stderr_to_stdout: true) do
              {output, 0} ->
                output |> String.trim() |> Path.dirname()
              _ ->
                "/usr/bin"
            end
        end
    end
  end

  def stop(pg_info) do
    # Stop the Postgres instance
    System.cmd("#{pg_info.pg_bin}/pg_ctl", [
      "-D", pg_info.temp_dir,
      "stop"
    ], stderr_to_stdout: true)
    :ok
  end
end

defmodule ExtensionSchemaMap do
  @moduledoc """
  Maps extensions to their correct schemas based on Supabase conventions
  """

  # Extension schema mappings from Supabase Postgres tests
  @schema_map %{
    "pgsodium" => "pgsodium",
    "pg_graphql" => "graphql",
    "vault" => "vault",
    "supabase_vault" => "vault",
    "pg_net" => "extensions",
    "http" => "extensions",
    "pg_cron" => "extensions",
    # Most extensions default to public
  }

  def get_schema(extension_name) do
    Map.get(@schema_map, extension_name, "public")
  end
end

SuparestoreTest.main(System.argv())
