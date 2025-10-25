Mix.install([
  {:postgrex, "~> 0.17"},
  {:jason, "~> 1.4"}
])

defmodule CatalogGenerator do
  defp current_user(), do: System.get_env("USER") || "postgres"
  @moduledoc """
  Generates a catalog of PostgreSQL objects from a given version + migration.

  Usage:
    nix run .#generate-catalog -- \\
      --pg-version 15 \\
      --pg-bin /path/to/postgres/bin \\
      --migration ./examples/supabase_migration.sql \\
      --catalog-db postgresql://localhost/catalogs
  """

  def main(args) do
    opts = parse_args(args)

    IO.puts("Starting catalog generation...")
    IO.puts("PostgreSQL version: #{opts.pg_version}")
    IO.puts("Migration file: #{opts.migration}")
    IO.puts("Catalog DB: #{opts.catalog_db}")

    # Use existing PostgreSQL if host/port provided, otherwise start temp instance
    if opts.pg_host && opts.pg_port do
      IO.puts("Using existing PostgreSQL at #{opts.pg_host}:#{opts.pg_port}")
      with {:ok, source_conn} <- connect_to_existing_db(opts.pg_host, opts.pg_port),
           {:ok, catalog_conn} <- connect_to_catalog_db(opts.catalog_db),
           :ok <- extract_and_store_catalog(source_conn, catalog_conn, opts.pg_version, opts.migration) do
        IO.puts("✓ Catalog generation completed successfully")
        GenServer.stop(source_conn)
        GenServer.stop(catalog_conn)
        :ok
      else
        {:error, reason} ->
          IO.puts("✗ Error: #{inspect(reason)}")
          System.halt(1)
      end
    else
      # Start temporary PostgreSQL instance
      with {:ok, temp_info} <- setup_temp_postgres(opts.pg_bin, opts.pg_version),
           :ok <- run_migration(temp_info, opts.migration),
           {:ok, source_conn} <- connect_to_temp_db(temp_info),
           {:ok, catalog_conn} <- connect_to_catalog_db(opts.catalog_db),
           :ok <- extract_and_store_catalog(source_conn, catalog_conn, opts.pg_version, opts.migration) do
        IO.puts("✓ Catalog generation completed successfully")
        cleanup_temp_postgres(temp_info)
        :ok
      else
        {:error, reason} ->
          IO.puts("✗ Error: #{inspect(reason)}")
          System.halt(1)
      end
    end
  end

  defp parse_args(args) do
    {opts, _, _} = OptionParser.parse(args,
      strict: [
        pg_version: :string,
        pg_bin: :string,
        migration: :string,
        catalog_db: :string,
        pg_host: :string,
        pg_port: :integer,
        help: :boolean
      ]
    )

    if opts[:help] do
      print_help()
      System.halt(0)
    end

    %{
      pg_version: opts[:pg_version] || "15",
      pg_bin: opts[:pg_bin] || "/nix/store/.../bin",
      migration: opts[:migration] || raise("--migration is required"),
      catalog_db: opts[:catalog_db] || raise("--catalog-db is required"),
      pg_host: opts[:pg_host],
      pg_port: opts[:pg_port]
    }
  end

  defp print_help do
    IO.puts("""
    Catalog Generator

    Usage:
      nix run .#generate-catalog -- [options]

    Options:
      --pg-version VERSION    PostgreSQL version (default: 15)
      --pg-bin PATH          Path to PostgreSQL bin directory
      --migration FILE       SQL migration file to apply
      --catalog-db URL       Catalog database connection URL
      --help                 Show this help

    Example:
      nix run .#generate-catalog -- \\
        --pg-version 15 \\
        --migration ./examples/supabase.sql \\
        --catalog-db postgresql://localhost/catalogs
    """)
  end

  defp setup_temp_postgres(pg_bin, _version) do
    temp_dir = Path.join(System.tmp_dir!(), "pgtemp_#{:erlang.unique_integer([:positive])}")
    File.mkdir_p!(temp_dir)

    IO.puts("Setting up temporary PostgreSQL in #{temp_dir}")

    # Initialize database
    {_, 0} = System.cmd("#{pg_bin}/initdb", ["-D", temp_dir], stderr_to_stdout: true)

    # Start PostgreSQL
    port = Enum.random(15432..25432)
    {_, 0} = System.cmd("#{pg_bin}/pg_ctl", [
      "-D", temp_dir,
      "-l", Path.join(temp_dir, "logfile"),
      "-o", "-p #{port}",
      "start"
    ], stderr_to_stdout: true)

    Process.sleep(2000)  # Wait for startup

    {:ok, %{dir: temp_dir, port: port, bin: pg_bin}}
  end

  defp cleanup_temp_postgres(temp_info) do
    System.cmd("#{temp_info.bin}/pg_ctl", ["-D", temp_info.dir, "stop"], stderr_to_stdout: true)
    File.rm_rf!(temp_info.dir)
  end

  defp connect_to_temp_db(temp_info) do
    Postgrex.start_link(
      hostname: "localhost",
      port: temp_info.port,
      username: current_user(),
      database: "postgres"
    )
  end

  defp connect_to_existing_db(host, port) do
    Postgrex.start_link([
      hostname: host,
      port: port,
      username: current_user(),
      database: "postgres"
    ])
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

  defp run_migration(temp_info, migration_file) do
    IO.puts("Running migration: #{migration_file}")

    # Use psql to execute the migration file (handles multiple statements)
    case System.cmd("#{temp_info.bin}/psql", [
      "-h", "localhost",
      "-p", "#{temp_info.port}",
      "-U", current_user(),
      "-d", "postgres",
      "-f", migration_file
    ], stderr_to_stdout: true) do
      {_output, 0} ->
        IO.puts("✓ Migration completed successfully")
        :ok
      {output, exit_code} ->
        {:error, "Migration failed [exit #{exit_code}]: #{output}"}
    end
  end

  defp extract_and_store_catalog(source_conn, catalog_conn, pg_version, migration_file) do
    migration_hash = compute_migration_hash(migration_file)

    IO.puts("Extracting catalog data...")

    # Extract all catalog data
    catalog_data = %{
      pg_version: pg_version,
      migration_hash: migration_hash,
      extensions: extract_extensions(source_conn),
      functions: extract_functions(source_conn),
      types: extract_types(source_conn),
      operators: extract_operators(source_conn),
      casts: extract_casts(source_conn),
      settings: extract_settings(source_conn)
    }

    IO.puts("Storing catalog (#{map_size(catalog_data)} categories)...")
    store_catalog(catalog_conn, catalog_data)
  end

  defp compute_migration_hash(file) do
    :crypto.hash(:sha256, File.read!(file))
    |> Base.encode16(case: :lower)
  end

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

    result.rows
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

    result.rows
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

    result.rows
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

    result.rows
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

    result.rows
  end

  defp extract_settings(conn) do
    result = Postgrex.query!(conn, """
      SELECT name, setting, unit, category
      FROM pg_settings
      WHERE source != 'default'
      ORDER BY name
    """, [])

    result.rows
  end

  defp store_catalog(conn, data) do
    # Store catalog version entry
    {:ok, _} = Postgrex.query(conn, """
      INSERT INTO catalog_versions (pg_version, migration_hash, created_at)
      VALUES ($1, $2, NOW())
      ON CONFLICT (pg_version, migration_hash) DO UPDATE
        SET created_at = NOW()
      RETURNING id
    """, [data.pg_version, data.migration_hash])

    # Store each category
    store_extensions(conn, data.pg_version, data.migration_hash, data.extensions)
    store_functions(conn, data.pg_version, data.migration_hash, data.functions)
    store_types(conn, data.pg_version, data.migration_hash, data.types)
    store_operators(conn, data.pg_version, data.migration_hash, data.operators)
    store_casts(conn, data.pg_version, data.migration_hash, data.casts)
    store_settings(conn, data.pg_version, data.migration_hash, data.settings)

    :ok
  end

  # Store helper functions (abbreviated for space)
  defp store_extensions(conn, pg_ver, hash, rows) do
    Enum.each(rows, fn [name, version, schema] ->
      Postgrex.query!(conn, """
        INSERT INTO catalog_extensions (pg_version, migration_hash, name, version, schema)
        VALUES ($1, $2, $3, $4, $5)
        ON CONFLICT DO NOTHING
      """, [pg_ver, hash, name, version, schema])
    end)
  end

  defp store_functions(conn, pg_ver, hash, rows) do
    Enum.each(rows, fn [schema, name, args, definition, extension] ->
      Postgrex.query!(conn, """
        INSERT INTO catalog_functions (pg_version, migration_hash, schema, name, args, definition, extension)
        VALUES ($1, $2, $3, $4, $5, $6, $7)
        ON CONFLICT DO NOTHING
      """, [pg_ver, hash, schema, name, args, definition, extension])
    end)
  end

  defp store_types(conn, pg_ver, hash, rows) do
    Enum.each(rows, fn [schema, name, kind, extension] ->
      Postgrex.query!(conn, """
        INSERT INTO catalog_types (pg_version, migration_hash, schema, name, kind, extension)
        VALUES ($1, $2, $3, $4, $5, $6)
        ON CONFLICT DO NOTHING
      """, [pg_ver, hash, schema, name, kind, extension])
    end)
  end

  defp store_operators(conn, pg_ver, hash, rows) do
    Enum.each(rows, fn [schema, name, leftarg, rightarg, extension] ->
      Postgrex.query!(conn, """
        INSERT INTO catalog_operators (pg_version, migration_hash, schema, name, leftarg, rightarg, extension)
        VALUES ($1, $2, $3, $4, $5, $6, $7)
        ON CONFLICT DO NOTHING
      """, [pg_ver, hash, schema, name, leftarg, rightarg, extension])
    end)
  end

  defp store_casts(conn, pg_ver, hash, rows) do
    Enum.each(rows, fn [source, target, context, extension] ->
      Postgrex.query!(conn, """
        INSERT INTO catalog_casts (pg_version, migration_hash, source_type, target_type, context, extension)
        VALUES ($1, $2, $3, $4, $5, $6)
        ON CONFLICT DO NOTHING
      """, [pg_ver, hash, source, target, context, extension])
    end)
  end

  defp store_settings(conn, pg_ver, hash, rows) do
    Enum.each(rows, fn [name, setting, unit, category] ->
      Postgrex.query!(conn, """
        INSERT INTO catalog_settings (pg_version, migration_hash, name, setting, unit, category)
        VALUES ($1, $2, $3, $4, $5, $6)
        ON CONFLICT DO NOTHING
      """, [pg_ver, hash, name, setting, unit, category])
    end)
  end
end

CatalogGenerator.main(System.argv())
