\set ON_ERROR_STOP on
\getenv baz_password BAZ_PASSWORD
\getenv queue_password QUEUE_PASSWORD
\getenv queue_reader_password QUEUE_READER_PASSWORD
\getenv baz_vector_password BAZ_VECTOR_PASSWORD

SELECT format('CREATE ROLE %I LOGIN', r)
FROM unnest(ARRAY['baz', 'queue', 'queue_reader', 'baz_vector']) AS r
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r)
\gexec

ALTER ROLE baz PASSWORD :'baz_password';
ALTER ROLE queue PASSWORD :'queue_password';
ALTER ROLE queue_reader PASSWORD :'queue_reader_password';
ALTER ROLE baz_vector PASSWORD :'baz_vector_password';

SELECT format('GRANT %I TO CURRENT_USER', r)
FROM unnest(ARRAY['baz', 'queue', 'baz_vector']) AS r
\gexec
GRANT queue TO baz;

SELECT format('CREATE DATABASE %I', d)
FROM unnest(ARRAY['baz', 'pgmq']) AS d
WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = d)
\gexec

GRANT ALL PRIVILEGES ON DATABASE baz TO baz;
GRANT CONNECT ON DATABASE baz TO baz_vector;
ALTER ROLE baz IN DATABASE baz SET search_path = platform, code_rag, public;
ALTER ROLE baz_vector IN DATABASE baz SET search_path = code_rag, platform, public;

ALTER DATABASE pgmq OWNER TO queue;
REVOKE ALL ON DATABASE pgmq FROM queue_reader;
GRANT CONNECT ON DATABASE pgmq TO queue_reader;

\connect baz

CREATE SCHEMA IF NOT EXISTS platform;
CREATE SCHEMA IF NOT EXISTS code_rag;
GRANT ALL PRIVILEGES ON SCHEMA platform, code_rag TO baz;
ALTER SCHEMA code_rag OWNER TO baz_vector;
GRANT USAGE ON SCHEMA platform TO baz_vector;
GRANT SELECT ON ALL TABLES IN SCHEMA platform TO baz_vector;
GRANT ALL ON ALL TABLES IN SCHEMA code_rag TO baz_vector;
GRANT ALL ON ALL SEQUENCES IN SCHEMA code_rag TO baz_vector;
ALTER DEFAULT PRIVILEGES FOR ROLE baz IN SCHEMA code_rag GRANT ALL ON TABLES TO baz_vector;
ALTER DEFAULT PRIVILEGES FOR ROLE baz IN SCHEMA code_rag GRANT ALL ON SEQUENCES TO baz_vector;

\connect pgmq

ALTER SCHEMA public OWNER TO queue;
ALTER DEFAULT PRIVILEGES FOR ROLE queue GRANT USAGE ON SCHEMAS TO queue_reader;
ALTER DEFAULT PRIVILEGES FOR ROLE queue GRANT SELECT ON TABLES TO queue_reader;

SELECT stmt
FROM (VALUES
  ('GRANT USAGE ON SCHEMA pgmq TO queue_reader'),
  ('GRANT SELECT ON ALL TABLES IN SCHEMA pgmq TO queue_reader')
) AS s(stmt)
WHERE EXISTS (SELECT 1 FROM pg_namespace WHERE nspname = 'pgmq')
\gexec
