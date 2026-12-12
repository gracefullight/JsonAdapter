-- Shared conformance schema + seed for H2 (the JSP adapter's test database).
-- Same tables and seed rows as conformance-schema.sql; H2's identity syntax
-- differs, the idempotency table uses CLOB/TIMESTAMP like the suites
-- elsewhere, and ja_uploads.claimed is INT (contract B.9.1: the flag is an
-- integer-like 0/1 column on every database). Run on a fresh (or emptied)
-- database before each case.
DROP TABLE IF EXISTS users;
DROP TABLE IF EXISTS ja_idempotency_keys;
DROP TABLE IF EXISTS ja_uploads;
DROP TABLE IF EXISTS users_with_photo;
CREATE TABLE users (
  id INT AUTO_INCREMENT PRIMARY KEY,
  name VARCHAR(100) NOT NULL,
  age INT,
  status VARCHAR(20)
);
CREATE TABLE ja_idempotency_keys (
  idempotency_key VARCHAR(128) PRIMARY KEY,
  fingerprint VARCHAR(2000) NOT NULL,
  response_body CLOB NULL,
  created_at TIMESTAMP NOT NULL
);
CREATE TABLE ja_uploads (
  path VARCHAR(512) PRIMARY KEY,
  claimed INT NOT NULL DEFAULT 0,
  created_at TIMESTAMP NOT NULL
);
CREATE TABLE users_with_photo (
  id INT AUTO_INCREMENT PRIMARY KEY,
  name VARCHAR(100) NOT NULL,
  photo VARCHAR(512)
);
INSERT INTO users (id, name, age, status) VALUES (1, 'alice', 30, 'active');
INSERT INTO users (id, name, age, status) VALUES (2, 'bob', 40, 'active');
INSERT INTO users (id, name, age, status) VALUES (3, 'carol', 20, 'inactive');
INSERT INTO users (id, name, age, status) VALUES (4, 'dave', 50, 'active');
-- H2's AUTO_INCREMENT sequence survives table recreation in the same
-- in-memory database, so restart it explicitly: the first insert after a
-- reseed must report id 5 on every run.
ALTER TABLE users ALTER COLUMN id RESTART WITH 5;
