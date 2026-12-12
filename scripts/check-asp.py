"""Static checks for the Classic ASP adapter.

Extends the inline CI job in .github/workflows/ci.yml with insert_id
guards: on SQL Server both write engines must run SCOPE_IDENTITY() in the
same batch as the INSERT (never as a separate statement, which is another
scope and returns NULL), and the legacy @@IDENTITY follow-up must only run
outside that SQL Server branch.

Run: python3 scripts/check-asp.py
"""
import os
import re
import sys

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "ASP")
BAD = []


def read_text(path):
    with open(path, encoding="utf-8") as fh:
        return fh.read().replace("\r\n", "\n")


def check(path, needle, why):
    if needle not in read_text(path):
        BAD.append(path + ": missing " + why + ": " + needle)


exec_path = os.path.join(ROOT, "inc", "ja_db_exec.asp")
v3_path = os.path.join(ROOT, "inc", "ja_v3_db.asp")

# The SQL Server detection helper exists and is used by both engines.
for path in (exec_path, v3_path):
    check(path, "JaIsSqlServerConnection", "SQL Server detection helper")
    check(path, "JaFindInsertId", "same-batch insert_id reader")
    check(path, "JaAffectedValue", "affected-count fallback")

for path in (exec_path, v3_path):
    text = read_text(path)
    # SCOPE_IDENTITY() must be appended to the write batch...
    if '; SELECT SCOPE_IDENTITY() AS insert_id' not in text:
        BAD.append(path + ": SCOPE_IDENTITY() must be appended to the write batch")
    # ...never executed as a standalone follow-up statement (another scope).
    if re.search(r'Execute\("[^"]*SCOPE_IDENTITY', text):
        BAD.append(path + ": SCOPE_IDENTITY() must not run as a separate statement")

# The legacy @@IDENTITY lookup stays only in the non-SQL-Server branch.
for path in (exec_path, v3_path):
    text = read_text(path)
    idx = text.find('SELECT @@IDENTITY AS insert_id')
    if idx < 0:
        BAD.append(path + ": legacy @@IDENTITY follow-up missing in non-SQL-Server branch")
    elif "Else" not in text[max(0, idx - 400):idx]:
        BAD.append(path + ": @@IDENTITY follow-up must stay in the non-SQL-Server branch")

if BAD:
    print("\n".join(BAD))
    sys.exit(1)
print("ASP insert_id checks passed: SCOPE_IDENTITY() runs in the write batch; @@IDENTITY stays legacy-only")
