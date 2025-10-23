-- Minimal example migration
-- Use this for testing the catalog generator with basic extensions

CREATE EXTENSION IF NOT EXISTS "uuid-ossp";
CREATE EXTENSION IF NOT EXISTS "pgcrypto";
CREATE EXTENSION IF NOT EXISTS "pg_trgm";

-- Create a simple custom function for testing
CREATE OR REPLACE FUNCTION public.example_function(x INTEGER)
RETURNS INTEGER AS $$
BEGIN
    RETURN x * 2;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- Create a simple custom type
CREATE TYPE public.example_status AS ENUM ('active', 'inactive', 'pending');
