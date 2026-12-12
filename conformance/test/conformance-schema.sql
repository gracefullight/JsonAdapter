-- Shared conformance schema + seed (portable dialect: SQLite, H2, MySQL,
-- PostgreSQL). SQL Server uses conformance-schema-sqlserver.sql instead.
-- Run this file on a fresh (or emptied) database before each case; every case
-- in conformance/cases/*.json names the state it needs, and "seed" is the
-- default: the four users below plus an empty idempotency table. The 'other'
-- connection in fixture.json points at a database carrying the same tables,
-- so a write there is visible next to 'main' for the mixed-connection case.
DROP TABLE IF EXISTS users;
DROP TABLE IF EXISTS ja_idempotency_keys;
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
INSERT INTO users (name, age, status) VALUES ('alice', 30, 'active');
INSERT INTO users (name, age, status) VALUES ('bob', 40, 'active');
INSERT INTO users (name, age, status) VALUES ('carol', 20, 'inactive');
INSERT INTO users (name, age, status) VALUES ('dave', 50, 'active');
