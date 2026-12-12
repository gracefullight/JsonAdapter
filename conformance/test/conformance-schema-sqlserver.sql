-- Shared conformance schema + seed for SQL Server (Classic ASP / .NET SQL
-- Server deployments). Run this file on a fresh (or emptied) database before
-- each case; every case in conformance/cases/*.json names the state it needs,
-- and "seed" is the default: the four users below plus an empty idempotency
-- table. The 'other' connection in fixture.json points at a database carrying
-- the same tables, so a write there is visible next to 'main' for the
-- mixed-connection case.
IF OBJECT_ID(N'dbo.users', N'U') IS NOT NULL DROP TABLE dbo.users;
IF OBJECT_ID(N'dbo.ja_idempotency_keys', N'U') IS NOT NULL DROP TABLE dbo.ja_idempotency_keys;
CREATE TABLE dbo.users (
  id           INT IDENTITY(1,1) NOT NULL PRIMARY KEY,
  name         NVARCHAR(100) NOT NULL,
  age          INT NULL,
  status       NVARCHAR(20) NULL
);
CREATE TABLE dbo.ja_idempotency_keys (
  idempotency_key NVARCHAR(128) NOT NULL PRIMARY KEY,
  fingerprint     NVARCHAR(MAX) NOT NULL,
  response_body   NVARCHAR(MAX) NULL,
  created_at      DATETIME2 NOT NULL
);
INSERT INTO dbo.users (name, age, status) VALUES ('alice', 30, 'active');
INSERT INTO dbo.users (name, age, status) VALUES ('bob', 40, 'active');
INSERT INTO dbo.users (name, age, status) VALUES ('carol', 20, 'inactive');
INSERT INTO dbo.users (name, age, status) VALUES ('dave', 50, 'active');
