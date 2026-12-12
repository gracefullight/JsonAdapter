"""Static checks for the Classic ASP adapter.

Extends the inline CI job in .github/workflows/ci.yml with insert_id
guards: on SQL Server both write engines must run SCOPE_IDENTITY() in the
same batch as the INSERT (never as a separate statement, which is another
scope and returns NULL), and the legacy @@IDENTITY follow-up must only run
outside that SQL Server branch. It also guards the VBScript short-circuit
trap: And/Or never short-circuit, so a condition must not combine
JaIsDict(<name>) with a member call on the same name (<name>.) on one line --
use nested Ifs instead.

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

# VBScript does not short-circuit And/Or: a line such as
#   If Err.Number = 0 And JaIsDict(v) And v.Exists("allow") Then
# evaluates v.Exists even when JaIsDict(v) is False (a plain True/False hook
# result), raising "Object required" and refusing every v2 request. A
# condition must never combine JaIsDict(<name>) with a member call on the
# same name (<name>.) through And/Or on one line; use nested Ifs.
for base, _, names in os.walk(ROOT):
    for name in sorted(names):
        if not name.endswith(".asp"):
            continue
        path = os.path.join(base, name)
        for lineno, line in enumerate(read_text(path).splitlines(), 1):
            code = re.sub(r'"(?:[^"]|"")*"', '""', line)
            code = code.split("'", 1)[0]
            if not re.search(r"\b(And|Or)\b", code, re.I):
                continue
            for var in re.findall(r"JaIsDict\(\s*([A-Za-z_][A-Za-z0-9_]*)", code, re.I):
                if re.search(r"\b" + re.escape(var) + r"\s*\.", code, re.I):
                    BAD.append(
                        path + ":" + str(lineno) + ": JaIsDict(" + var + ") combined with "
                        + var + ". member call through And/Or on one line; VBScript does "
                        "not short-circuit, use nested Ifs"
                    )

# Array parameters (contract B.4): the v3 engine must validate them in
# JaV3BindParams (bounded by filters.max_in_values, elements collected with
# JaCollectScalarArray) and expand each :name occurrence in JaV3BuildCommand
# into one ? per element -- never a single ? for an array value, and never
# concatenated values.
v3_text = read_text(v3_path)
check(v3_path, "array_params", "array parameter declaration read from the query definition")
check(v3_path, "__array_", "array elements dictionary keyed by __array_<name>")
check(v3_path, "JaV3ArrayPlaceholders", "per-occurrence placeholder expansion helper")
for fn in ("JaV3BindParams2", "JaV3BuildCommand"):
    match = re.search(r"(?:Function|Sub) " + fn + r".*?End (?:Function|Sub)", v3_text, re.S)
    if not match:
        BAD.append(v3_path + ": " + fn + " not found")
    elif fn == "JaV3BindParams2" and "JaCollectScalarArray" not in match.group(0):
        BAD.append(v3_path + ": JaV3BindParams2 must collect array elements with JaCollectScalarArray (scalar check)")
    elif fn == "JaV3BuildCommand" and "JaV3ArrayPlaceholders(paramBindings" not in match.group(0):
        BAD.append(v3_path + ": JaV3BuildCommand must expand :name through JaV3ArrayPlaceholders (one ? per element)")

# The config helper exists and the example declares at least one array query.
config_path = os.path.join(ROOT, "config.example.asp")
check(config_path, "Function JaV3ArrayParams", "JaV3ArrayParams config helper")
check(config_path, "getUsersByIdsV3", "example array-parameter query")

# Batch writes (contract B.2.3): every BeginTrans must have a matching
# CommitTrans and RollbackTrans in the SAME function, and the batch engine
# must refuse pre-execution (auth/validation), roll back on a step failure,
# and never leave the transaction open. VBScript has no short-circuit, so the
# batch code must also keep the JaIsDict/member-call trap out of And/Or lines
# (checked above for the whole tree).
for base, _, names in os.walk(ROOT):
    for name in sorted(names):
        if not name.endswith(".asp"):
            continue
        path = os.path.join(base, name)
        text = read_text(path)
        for match in re.finditer(r"(?:Function|Sub)\s+(\w+).*?End (?:Function|Sub)", text, re.S):
            body = match.group(0)
            if "BeginTrans" in body:
                if "CommitTrans" not in body:
                    BAD.append(path + ": " + match.group(1) + " calls BeginTrans without CommitTrans in the same function")
                if "RollbackTrans" not in body:
                    BAD.append(path + ": " + match.group(1) + " calls BeginTrans without RollbackTrans in the same function")

batch_match = re.search(r"Function JaV3RunBatch.*?End Function", v3_text, re.S)
if not batch_match:
    BAD.append(v3_path + ": JaV3RunBatch not found")
else:
    batch_body = batch_match.group(0)
    for needle, why in (
        ("BeginTrans", "the batch transaction must begin with BeginTrans"),
        ("CommitTrans", "the batch transaction must commit with CommitTrans"),
        ("RollbackTrans", "the batch transaction must roll back with RollbackTrans"),
        ("JaAuthCheckV3", "the auth hook must run for every batch step in phase 1"),
        ("JaV3BindParamsBatch", "every batch step's parameters must validate before the transaction starts"),
        ("JaV3ExecuteBatchStep", "steps must execute through the batch step executor"),
    ):
        if needle not in batch_body:
            BAD.append(v3_path + ": " + why + ": " + needle)
    if "JaProblemBodyWithStep" not in batch_body:
        BAD.append(v3_path + ": batch refusals must carry the failing step index (JaProblemBodyWithStep)")
    # An omitted "params" key arrives as Nothing and must pass through to the
    # binder (IsEmpty(Nothing) is False, so the old IsEmpty guard refused it).
    if "Not paramsObj Is Nothing" not in batch_body:
        BAD.append(v3_path + ": an omitted batch params key (Nothing) must be accepted like a single write")
    if "If Not IsEmpty(paramsObj)" in batch_body:
        BAD.append(v3_path + ": the IsEmpty(paramsObj) guard refuses an omitted params key (Nothing is not Empty)")
    # expect.affected is client-controlled: CLng everywhere (CInt overflows
    # above 32767, inside the open transaction).
    if "CLng(prepared(\"expect_" not in batch_body:
        BAD.append(v3_path + ": batch expect values must be read with CLng, not CInt")
    if "CInt(prepared(\"expect_" in batch_body:
        BAD.append(v3_path + ": CInt on a client-controlled expect value overflows above 32767")

step_match = re.search(r"Function JaV3ExecuteBatchStep.*?End Function", v3_text, re.S)
if not step_match:
    BAD.append(v3_path + ": JaV3ExecuteBatchStep not found")
else:
    step_body = step_match.group(0)
    for needle, why in (
        ("batch_failed", "failed expectations and missing insert ids must answer 409 batch_failed"),
        ("JaV3ExecuteWrite", "batch steps must reuse the single-write executor (SCOPE_IDENTITY handling)"),
        ("expectAffected", "expect.affected must be checked inside the transaction"),
        ("JaV3SqlFirstKeyword", "a batch step may report a connection-scoped insert id only for INSERT/REPLACE"),
    ):
        if needle not in step_body:
            BAD.append(v3_path + ": " + why + ": " + needle)
    # The stale @@IDENTITY of an earlier step must be dropped for non-inserts.
    if 'resultBody.Remove "insertId"' not in step_body:
        BAD.append(v3_path + ": JaV3ExecuteBatchStep must drop a stale insertId for non-INSERT steps")
    # $insertId indexes are client-controlled: CLng, never CInt.
    if "CInt(bindings(bk))" in step_body:
        BAD.append(v3_path + ": CInt on a client-controlled $insertId index overflows; use CLng")

check(v3_path, "Function JaV3SqlFirstKeyword", "first-keyword helper for the batch insert-id rule")

if BAD:
    print("\n".join(BAD))
    sys.exit(1)
print("ASP checks passed: SCOPE_IDENTITY() runs in the write batch; @@IDENTITY stays legacy-only; closed recordsets are skipped; SQL Server detection is DBMS-name first; no JaIsDict/member-call And-Or conditions; array parameters validate and expand per element")
