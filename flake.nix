{
  description = "PostgreSQL backup catalog generator and validator";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs = { self, nixpkgs, flake-utils }:
    flake-utils.lib.eachDefaultSystem (system:
      let
        pkgs = nixpkgs.legacyPackages.${system};
        elixir = pkgs.beam.packages.erlang.elixir;

        # Catalog Generator Script
        catalogGeneratorScript = ./scripts/catalog_generator.exs;

        # Backup Validator Script
        backupValidatorScript = ./scripts/backup_validator.exs;

        # Test Suite Script
        testSuiteScript = ./scripts/test_suite.exs;

        # Wrapper for catalog generator
        catalogGeneratorBin = pkgs.writeShellScriptBin "generate-catalog" ''
          mkdir -p .nix-mix .nix-hex
          export MIX_HOME=$PWD/.nix-mix
          export HEX_HOME=$PWD/.nix-hex
          export PATH=$MIX_HOME/bin:$HEX_HOME/bin:$PATH
          export ELIXIR_ERL_OPTIONS="+fnu"

          # Make PostgreSQL binaries available
          export PATH=${pkgs.postgresql_15}/bin:${pkgs.postgresql_14}/bin:${pkgs.postgresql_13}/bin:${pkgs.postgresql_16}/bin:$PATH

          ${elixir}/bin/elixir ${catalogGeneratorScript} "$@"
        '';

        # Wrapper for backup validator
        backupValidatorBin = pkgs.writeShellScriptBin "validate-backup" ''
          mkdir -p .nix-mix .nix-hex
          export MIX_HOME=$PWD/.nix-mix
          export HEX_HOME=$PWD/.nix-hex
          export PATH=$MIX_HOME/bin:$HEX_HOME/bin:$PATH
          export ELIXIR_ERL_OPTIONS="+fnu"

          ${elixir}/bin/elixir ${backupValidatorScript} "$@"
        '';

        # Wrapper for test suite
        testSuiteBin = pkgs.writeShellScriptBin "test-suite" ''
          mkdir -p .nix-mix .nix-hex
          export MIX_HOME=$PWD/.nix-mix
          export HEX_HOME=$PWD/.nix-hex
          export PATH=$MIX_HOME/bin:$HEX_HOME/bin:$PATH
          export ELIXIR_ERL_OPTIONS="+fnu"

          # Make PostgreSQL and WAL-G available
          export PATH=${pkgs.postgresql_17}/bin:${pkgs.postgresql_16}/bin:${pkgs.postgresql_15}/bin:$PATH
          export PATH=${pkgs.wal-g}/bin:$PATH

          ${elixir}/bin/elixir ${testSuiteScript} "$@"
        '';

      in
      {
        packages = {
          generate-catalog = catalogGeneratorBin;
          validate-backup = backupValidatorBin;
          test-suite = testSuiteBin;
          default = backupValidatorBin;
        };

        apps = {
          generate-catalog = {
            type = "app";
            program = "${catalogGeneratorBin}/bin/generate-catalog";
          };

          validate-backup = {
            type = "app";
            program = "${backupValidatorBin}/bin/validate-backup";
          };

          test-suite = {
            type = "app";
            program = "${testSuiteBin}/bin/test-suite";
          };

          default = self.apps.${system}.validate-backup;
        };

        checks = {
          # Basic validation that the tools build correctly
          # Note: Full test suite requires network access and is best run with:
          #   nix run .#test-suite
          tools-build = pkgs.runCommand "suparestore-tools-check" {} ''
            # Verify all tools are built
            test -f ${catalogGeneratorBin}/bin/generate-catalog
            test -f ${backupValidatorBin}/bin/validate-backup
            test -f ${testSuiteBin}/bin/test-suite

            mkdir -p $out
            echo "All tools built successfully" > $out/result
          '';

          # Compile check for Elixir scripts
          scripts-compile = pkgs.runCommand "suparestore-scripts-compile" {
            buildInputs = [ elixir ];
          } ''
            export HOME=$TMPDIR
            mkdir -p .nix-mix .nix-hex
            export MIX_HOME=$PWD/.nix-mix
            export HEX_HOME=$PWD/.nix-hex
            export PATH=$MIX_HOME/bin:$HEX_HOME/bin:$PATH
            export ELIXIR_ERL_OPTIONS="+fnu"

            # Compile each script by running with --help to verify syntax
            echo "Checking catalog_generator.exs..."
            ${elixir}/bin/elixir ${catalogGeneratorScript} --help > /dev/null

            echo "Checking backup_validator.exs..."
            ${elixir}/bin/elixir ${backupValidatorScript} --help > /dev/null

            echo "Checking test_suite.exs..."
            ${elixir}/bin/elixir ${testSuiteScript} --help > /dev/null

            mkdir -p $out
            echo "All scripts checked successfully" > $out/result
          '';
        };

        devShells.default = pkgs.mkShell {
          buildInputs = with pkgs; [
            elixir
            postgresql_15
            postgresql_14
            postgresql_13
            postgresql_16
            postgresql_17
            wal-g
          ];

          shellHook = ''
            mkdir -p .nix-mix .nix-hex
            export MIX_HOME=$PWD/.nix-mix
            export HEX_HOME=$PWD/.nix-hex
            export PATH=$MIX_HOME/bin:$HEX_HOME/bin:$PATH
            export ELIXIR_ERL_OPTIONS="+fnu"

            echo "Suparestore development environment"
            echo ""
            echo "Available commands:"
            echo "  nix run .#generate-catalog -- --help"
            echo "  nix run .#validate-backup -- --help"
            echo "  nix run .#test-suite -- --help"
            echo ""
            echo "Example: Generate catalog for PG 15"
            echo "  nix run .#generate-catalog -- \\"
            echo "    --pg-version 15 \\"
            echo "    --pg-bin \$(which postgres | xargs dirname) \\"
            echo "    --migration ./examples/supabase.sql \\"
            echo "    --catalog-db postgresql://localhost/catalogs"
            echo ""
            echo "Example: Run test suite"
            echo "  nix run .#test-suite -- --verbose"
          '';
        };
      }
    );
}
