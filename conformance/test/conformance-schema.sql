-- Shared conformance schema + seed (SQLite, MySQL, PostgreSQL). H2 uses
-- conformance-schema-h2.sql and SQL Server conformance-schema-sqlserver.sql
-- instead -- the identity-column DDL differs per dialect, the tables and
-- seed rows are identical.
-- Run this file on a fresh (or emptied) database before each case; every case
-- in conformance/cases/*.json names the state it needs, and "seed" is the
-- default: the four users below plus an empty idempotency table. The 'other'
-- connection in fixture.json points at a database carrying the same tables,
-- so a write there is visible next to 'main' for the mixed-connection case.
DROP TABLE IF EXISTS users;
DROP TABLE IF EXISTS ja_idempotency_keys;
DROP TABLE IF EXISTS ja_uploads;
DROP TABLE IF EXISTS users_with_photo;
CREATE TABLE users (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  name VARCHAR(100) NOT NULL,
  age INTEGER,
  status VARCHAR(20)
);
CREATE TABLE ja_idempotency_keys (
  idempotency_key TEXT PRIMARY KEY,
  fingerprint TEXT NOT NULL,
  response_body TEXT NULL,
  created_at TEXT NOT NULL
);
CREATE TABLE ja_uploads (
  path TEXT PRIMARY KEY,
  claimed INTEGER NOT NULL DEFAULT 0,
  created_at TEXT NOT NULL
);
CREATE TABLE users_with_photo (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  name VARCHAR(100) NOT NULL,
  photo VARCHAR(512)
);
INSERT INTO users (name, age, status) VALUES ('alice', 30, 'active');
INSERT INTO users (name, age, status) VALUES ('bob', 40, 'active');
INSERT INTO users (name, age, status) VALUES ('carol', 20, 'inactive');
INSERT INTO users (name, age, status) VALUES ('dave', 50, 'active');
