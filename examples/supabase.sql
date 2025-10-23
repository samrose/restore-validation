-- Example Supabase-like migration
-- This enables common extensions and configurations used in Supabase projects
-- Use this as the --migration parameter to catalog a Supabase-compatible database

-- Core extensions
CREATE EXTENSION IF NOT EXISTS "uuid-ossp" WITH SCHEMA extensions;
CREATE EXTENSION IF NOT EXISTS "pgcrypto" WITH SCHEMA extensions;
CREATE EXTENSION IF NOT EXISTS "pgjwt" WITH SCHEMA extensions;

-- PostGIS for location data
CREATE EXTENSION IF NOT EXISTS "postgis" WITH SCHEMA extensions;

-- Full text search
CREATE EXTENSION IF NOT EXISTS "pg_trgm" WITH SCHEMA public;

-- HTTP client
CREATE EXTENSION IF NOT EXISTS "http" WITH SCHEMA extensions;

-- Supabase-specific extensions
CREATE EXTENSION IF NOT EXISTS "pgsodium" WITH SCHEMA pgsodium;
CREATE EXTENSION IF NOT EXISTS "supabase_vault" WITH SCHEMA vault;

-- Vector similarity search (for AI/ML)
-- CREATE EXTENSION IF NOT EXISTS "vector" WITH SCHEMA extensions;

-- Create schemas if they don't exist
CREATE SCHEMA IF NOT EXISTS extensions;
CREATE SCHEMA IF NOT EXISTS pgsodium;
CREATE SCHEMA IF NOT EXISTS vault;

-- Basic configuration settings (these would normally be in postgresql.conf)
-- Included here for reference - actual settings are read from pg_settings

-- Note: Some settings like shared_preload_libraries cannot be set via SQL
-- and must be configured before database startup
