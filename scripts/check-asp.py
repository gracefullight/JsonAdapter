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

# JaFindInsertId must skip closed recordsets: ADO returns the INSERT's
# row-count result first as a CLOSED recordset (State 0) and the SELECT as
# the next recordset. Exiting the loop on a closed recordset loses the id.
exec_text = read_text(exec_path)
loop_match = re.search(r"Function JaFindInsertId.*?End Function", exec_text, re.S)
if not loop_match:
    BAD.append(exec_path + ": JaFindInsertId not found")
else:
    loop = loop_match.group(0)
    if re.search(r"State\s*=\s*0\s+Then\s+Exit", loop):
        BAD.append(exec_path + ": JaFindInsertId must not exit on a closed (State 0) recordset; skip it and advance")
    if "State <> 0" not in loop and "State = 1" not in loop:
        BAD.append(exec_path + ": JaFindInsertId must only read fields on an open recordset")
    if "NextRecordset" not in loop:
        BAD.append(exec_path + ": JaFindInsertId must advance with NextRecordset")

# SQL Server detection must stay narrow: DBMS name first, then only the
# Provider value and the Driver= value -- no paging.dialect fallback and no
# substring search over the whole connection string.
if "DBMS Name" not in exec_text:
    BAD.append(exec_path + ": SQL Server detection must read conn.Properties(\"DBMS Name\") first")
if "offset_fetch" in exec_text:
    BAD.append(exec_path + ": paging.dialect offset_fetch must not be used for SQL Server detection")
if re.search(r'InStr\([^)]*ConnectionString[^)]*\)\s*>\s*0', exec_text):
    BAD.append(exec_path + ": SQL Server detection must not substring-search the whole connection string")
if "JaConnStringValue" not in exec_text:
    BAD.append(exec_path + ": Driver= fallback must read only the Driver= value")

if BAD:
    print("\n".join(BAD))
    sys.exit(1)
print("ASP insert_id checks passed: SCOPE_IDENTITY() runs in the write batch; @@IDENTITY stays legacy-only; closed recordsets are skipped; SQL Server detection is DBMS-name first")
