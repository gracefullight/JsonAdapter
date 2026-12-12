-- Shared conformance schema + seed for H2 (the JSP adapter's test database).
-- Same tables and seed rows as conformance-schema.sql; H2's identity syntax
-- differs, and the idempotency table uses CLOB/TIMESTAMP like the suites
-- elsewhere. Run on a fresh (or emptied) database before each case.
DROP TABLE IF EXISTS users;
DROP TABLE IF EXISTS ja_idempotency_keys;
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
INSERT INTO users (name, age, status) VALUES ('alice', 30, 'active');
INSERT INTO users (name, age, status) VALUES ('bob', 40, 'active');
INSERT INTO users (name, age, status) VALUES ('carol', 20, 'inactive');
INSERT INTO users (name, age, status) VALUES ('dave', 50, 'active');
