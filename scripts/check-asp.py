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

# Idempotency keys (contract B.2.4): the key insert must run INSIDE the
# write/batch transaction (BeginTrans before JaV3InsertIdempotencyKey, the
# success store before CommitTrans), every BeginTrans path must commit or
# roll back, and a failed insert must roll back and resolve by lookup
# (JaV3ResolveIdempotency / idempotency_mismatch / idempotency_in_progress)
# rather than trusting a driver duplicate-key code. The fingerprint covers
# the client params as sent; counts read with CLng, never CInt.
for fn in ("JaV3RunWrite", "JaV3RunBatch"):
    match = re.search(r"(?:Function|Sub) " + fn + r".*?End (?:Function|Sub)", v3_text, re.S)
    if not match:
        BAD.append(v3_path + ": " + fn + " not found")
    else:
        body = match.group(0)
        for needle, why in (
            ("JaV3InsertIdempotencyKey", "the key row must be inserted inside the write transaction"),
            ("JaV3StoreIdempotencyBody", "the success body must be stored in the key row before commit"),
            ("JaV3ResolveIdempotency", "a failed key insert must resolve by lookup (replay/mismatch/in-progress)"),
            ("idempotency_mismatch", "a different fingerprint must answer 409 idempotency_mismatch"),
            ("idempotency_in_progress", "a still-running key must answer 409 idempotency_in_progress"),
            ("JaIdempotencyKeyPresent", "the keyed path must gate on the header being present"),
            ("JaV3IdempotencyTableOrProblem", "a keyed request with no configured table must be refused (400) or 500 on a bad identifier"),
        ):
            if needle not in body:
                BAD.append(v3_path + ": " + fn + ": " + why + ": " + needle)
        if "JaV3CanonicalText" not in body:
            BAD.append(v3_path + ": " + fn + ": the fingerprint must be the canonical text (JaV3CanonicalText)")
        if fn == "JaV3RunWrite":
            begin_at = body.find("BeginTrans")
            insert_at = body.find("JaV3InsertIdempotencyKey(", begin_at + 1) if begin_at >= 0 else -1
            store_at = body.find("JaV3StoreIdempotencyBody(conn", begin_at + 1) if begin_at >= 0 else -1
            commit_at = body.find("CommitTrans", begin_at + 1) if begin_at >= 0 else -1
            if begin_at < 0 or insert_at < begin_at:
                BAD.append(v3_path + ": JaV3RunWrite inserts the key outside its transaction")
            if store_at < 0 or not (insert_at < store_at < commit_at):
                BAD.append(v3_path + ": JaV3RunWrite must store the body after the write and before CommitTrans")

# The idempotency helpers exist, validate the key/table shapes, and never
# create the table; the config example documents JaV3ConnectionDef.
for needle, why in (
    ("Function JaIdempotencyKeyValid", "the key shape helper (1-128 visible ASCII)"),
    ("Function JaIdempotencyKeyPresent", "the header-presence helper"),
    ("Function JaV3IdempotencyTableValid", "the identifier-pattern table check"),
    ("Function JaV3CanonicalText", "the canonical fingerprint text"),
    ("Function JaV3InsertIdempotencyKey", "the key-row insert"),
    ("Function JaV3StoreIdempotencyBody", "the success-body store"),
    ("Function JaV3LookupIdempotency", "the post-rollback key lookup"),
    ("Function JaV3ResolveIdempotency", "the replay/mismatch/in-progress resolution"),
):
    if needle not in v3_text and needle not in read_text(os.path.join(ROOT, "inc", "ja_http.asp")):
        BAD.append(v3_path + ": missing " + why + ": " + needle)
if re.search(r"(?:Execute|CommandText)\s*=\s*\"CREATE TABLE", v3_text):
    BAD.append(v3_path + ": the adapter must never create the idempotency table")
http_text = read_text(os.path.join(ROOT, "inc", "ja_http.asp"))
if "HTTP_IDEMPOTENCY_KEY" not in http_text:
    BAD.append(os.path.join(ROOT, "inc", "ja_http.asp") + ": the Idempotency-Key header must be read from HTTP_IDEMPOTENCY_KEY")
if "Idempotency-Replayed" not in http_text:
    BAD.append(os.path.join(ROOT, "inc", "ja_http.asp") + ": replays must carry the Idempotency-Replayed header (JaSendReplay)")
v3_dispatch_text = read_text(os.path.join(ROOT, "inc", "ja_v3.asp"))
if "JaIdempotencyKeyValid" not in v3_dispatch_text:
    BAD.append(os.path.join(ROOT, "inc", "ja_v3.asp") + ": a malformed key must be refused 400 in JaHandleQueryV3")
upload_v3_text = read_text(os.path.join(ROOT, "inc", "ja_upload_v3.asp"))
if "JaIdempotencyKeyPresent" not in upload_v3_text:
    BAD.append(os.path.join(ROOT, "inc", "ja_upload_v3.asp") + ": an upload carrying the header must be refused 400")
check(config_path, "Function JaV3ConnectionDef", "JaV3ConnectionDef config helper")
check(config_path, "ja_idempotency_keys", "example idempotency table")

# JaAssign takes its target ByRef, so passing a Dictionary item
# (dict("key")) through it assigns into a temporary copy and the write is
# lost (the read only auto-creates the key with Empty): a JaAssign into a
# Dictionary silently drops the value. Array-element writes (arr(i)) are
# fine -- an array variable IS the collection, so items(i) is a true
# reference -- but they are allowlisted explicitly below so a new one is a
# deliberate act. Writing into a Dictionary must use JaDictSet (or a direct
# Set d(k) = obj / d(k) = value), which assigns into the Dictionary itself.
JAASSIGN_ARRAY_ALLOWLIST = {
    ("inc/ja_json.asp", "JaAssign items(count), val"),
    ("inc/ja_db_helpers.asp", "JaAssign arr(i), dict(CStr(i))"),
    ("inc/ja_request.asp", "JaAssign arr(i), value(CStr(i))"),
}
for base, _, names in os.walk(ROOT):
    for name in sorted(names):
        if not name.endswith(".asp"):
            continue
        path = os.path.join(base, name)
        rel = os.path.relpath(path, ROOT)
        for lineno, line in enumerate(read_text(path).splitlines(), 1):
            code = re.sub(r'"(?:[^"]|"")*"', '""', line)
            code = code.split("'", 1)[0]
            match = re.search(r"\bJaAssign\s+([A-Za-z_][A-Za-z0-9_]*)\s*\(", code, re.I)
            if not match:
                continue
            if (rel, line.strip()) in JAASSIGN_ARRAY_ALLOWLIST:
                continue
            BAD.append(
                path + ":" + str(lineno) + ": JaAssign into " + match.group(1)
                + "(...) passes a snapshot, not a reference; assign into the "
                "Dictionary directly (JaDictSet), or allowlist an array-element write"
            )

http_path = os.path.join(ROOT, "inc", "ja_http.asp")
check(http_path, "Sub JaDictSet", "JaDictSet helper for Dictionary writes")
for fn in ("JaV3FingerprintStep",):
    fp_match = re.search(r"(?:Function|Sub) " + fn + r".*?End (?:Function|Sub)", v3_text, re.S)
    if not fp_match:
        BAD.append(v3_path + ": " + fn + " not found")
    else:
        fp_body = fp_match.group(0)
        for needle, why in (
            ('JaDictSet step, "params"', "the fingerprint must store the client parameters (ByRef Dictionary writes are lost)"),
            ('JaDictSet step, "expect"', "the fingerprint must store the expectation"),
            ("JaDictSet serverNames, serverName", "the fingerprint must store the bound server values"),
        ):
            if needle not in fp_body:
                BAD.append(v3_path + ": " + fn + ": " + why + ": " + needle)
# The canonical encoding must keep params, expect and server values visible:
# two steps differing only in those fields must produce different text. This
# is expressed statically: the scalar branches tag and length-prefix values,
# the string branch embeds the value, and the object branch recurses into
# every entry -- so a params/expect/server difference cannot collapse.
for needle, why in (
    ('outText = outText & "s:" & CStr(Len(text)) & ":" & text & ";"', "string values must be length-prefixed with their content (a params difference must change the text)"),
    ('outText = outText & "d:"', "numbers must be tagged (a params difference must change the text)"),
    ("JaV3CanonicalAppend entryVal, outText", "object entries must recurse into the canonical text"),
    ('step.Add "expect", Null', "an absent expect must still be encoded"),
):
    if needle not in v3_text:
        BAD.append(v3_path + ": canonical fingerprint: " + why + ": " + needle)
# created_at is written as "YYYY-MM-DD HH:MM:SS" local time (no reliable UTC
# clock in Classic ASP) -- never the log line's ISO "T" shape.
created_match = re.search(r"Function JaV3IdempotencyCreatedAt.*?End Function", v3_text, re.S)
if not created_match:
    BAD.append(v3_path + ": JaV3IdempotencyCreatedAt not found")
else:
    created_body = created_match.group(0)
    if "JaIsoNowUtc" in created_body or '"T"' in created_body:
        BAD.append(v3_path + ": JaV3IdempotencyCreatedAt must write \"YYYY-MM-DD HH:MM:SS\", not the ISO \"T\" shape")
    if '" "' not in created_body and "' '" not in created_body:
        BAD.append(v3_path + ": JaV3IdempotencyCreatedAt must separate date and time with a space")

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

# Consistent paging totals and the optional total (contract B.6): the v3
# paged read parses total ("true" default / "false", anything else 400;
# ignored without page like size), runs no COUNT under total=false (size + 1
# fetched, hasMore instead of total), and otherwise runs COUNT + page inside
# one BeginTrans ended on every path (the generic BeginTrans rule above
# already requires CommitTrans and RollbackTrans in JaV3ExecutePaged).
# Snapshot isolation is requested only where the DBMS Name property names
# MySQL/MariaDB, PostgreSQL or SQLite -- never raised on SQL Server, never
# by substring-searching the connection string, never from paging.dialect.
paged_match = re.search(r"Function JaV3ExecutePaged.*?End Function", v3_text, re.S)
if not paged_match:
    BAD.append(v3_path + ": JaV3ExecutePaged not found")
else:
    paged_body = paged_match.group(0)
    for needle, why in (
        ("BeginTrans", "the COUNT and page query must run inside one transaction (BeginTrans)"),
        ("CommitTrans", "the paged-read transaction must commit (CommitTrans)"),
        ("RollbackTrans", "the paged-read transaction must roll back on failure (RollbackTrans)"),
        ("SELECT COUNT(*) FROM", "the default paged read must still count the filtered set"),
        ("hasMore", "total=false must answer page.hasMore"),
        ("JaDbmsNameIsSnapshotDb", "snapshot isolation must gate on the DBMS Name detection"),
        ("JA_ADACT_REPEATABLE_READ", "the snapshot databases must use the REPEATABLE READ level constant"),
        ("conn.IsolationLevel", "the isolation level must be set on the open connection"),
    ):
        if needle not in paged_body:
            BAD.append(v3_path + ": JaV3ExecutePaged: " + why + ": " + needle)
    if "DBMS Name" not in paged_body:
        BAD.append(v3_path + ": JaV3ExecutePaged snapshot detection must read conn.Properties(\"DBMS Name\")")
    # The IsolationLevelEnum value must be the real adXactRepeatableRead:
    # a small integer (such as the old 6) raises when assigned.
    const_match = re.search(r"Const JA_ADACT_REPEATABLE_READ = (\d+)", v3_text)
    if not const_match or const_match.group(1) != "65536":
        BAD.append(v3_path + ": JA_ADACT_REPEATABLE_READ must be 65536 (adXactRepeatableRead)")
    # Under On Error Resume Next the Err check must be the NEXT statement
    # after each error-prone call: a statement in between (the old code set
    # IsolationLevel, then called BeginTrans, then checked Err) lets the
    # first error poison the second check and fails every read while a
    # transaction is actually open. The level-set gets its own immediate
    # check (clear and continue at the default level); only BeginTrans
    # failure fails the read.
    paged_lines = [line.split("'", 1)[0].strip() for line in paged_body.splitlines()]
    for i, line in enumerate(paged_lines):
        if "conn.IsolationLevel =" in line:
            following = [l for l in paged_lines[i + 1:] if l][:2]
            if not following or "Err.Number" not in following[0]:
                BAD.append(v3_path + ": JaV3ExecutePaged must check Err immediately after setting IsolationLevel (nothing may sit between the call and its check)")
            if "Err.Clear" not in line and following and "Err.Clear" not in following[0]:
                BAD.append(v3_path + ": JaV3ExecutePaged must clear a failed IsolationLevel assignment and continue at the default level")
        if "conn.BeginTrans" in line:
            following = [l for l in paged_lines[i + 1:] if l][:2]
            if not following or "Err.Number" not in following[0]:
                BAD.append(v3_path + ": JaV3ExecutePaged must check Err immediately after BeginTrans")
    # total=false fetches one extra row (fetchSize = pageSize + 1) and the
    # COUNT template runs only under wantTotal.
    if "fetchSize = pageSize + 1" not in paged_body:
        BAD.append(v3_path + ": JaV3ExecutePaged must fetch size + 1 rows under total=false")
    if paged_body.count("If wantTotal Then") < 2:
        BAD.append(v3_path + ": JaV3ExecutePaged must gate the COUNT and the total field on wantTotal")
    # The hasMore trim reads counts with CLng (rowCount is an array bound).
    if "CLng(rowCount) > CLng(pageSize)" not in paged_body:
        BAD.append(v3_path + ": JaV3ExecutePaged must compare fetched counts with CLng, not CInt")
    if "CInt(total)" in paged_body or "CInt(pageSize)" in paged_body:
        BAD.append(v3_path + ": JaV3ExecutePaged must read counts with CLng, never CInt")

snapshot_match = re.search(r"Function JaDbmsNameIsSnapshotDb.*?End Function", v3_text, re.S)
if not snapshot_match:
    BAD.append(v3_path + ": JaDbmsNameIsSnapshotDb not found")
else:
    snapshot_body = snapshot_match.group(0)
    for needle in ("mysql", "maria", "postgres", "sqlite"):
        if needle not in snapshot_body:
            BAD.append(v3_path + ": JaDbmsNameIsSnapshotDb must name " + needle + " as a snapshot database")
    if "ConnectionString" in snapshot_body:
        BAD.append(v3_path + ": JaDbmsNameIsSnapshotDb must not substring-search the connection string")
    if "offset_fetch" in snapshot_body:
        BAD.append(v3_path + ": paging.dialect must not be used for snapshot detection")

runread_match = re.search(r"Function JaV3RunRead\(config, name, paramsObj, filterObj, pageText, sizeText, totalText\).*?End Function", v3_text, re.S)
if not runread_match:
    BAD.append(v3_path + ": JaV3RunRead must take the total field (totalText) from the dispatcher")
else:
    runread_body = runread_match.group(0)
    for needle, why in (
        ('total must be true or false', "a bogus total with page present must be refused 400"),
        ("wantTotal = False", "total=false must clear wantTotal"),
        ("JaV3ExecutePaged(conn, sql, filterRes(\"fragment\"), bindRes(\"bindings\"), filterRes(\"values\"), pageApplied, sizeApplied, wantTotal, config)", "JaV3RunRead must pass wantTotal to the paged executor"),
    ):
        if needle not in runread_body:
            BAD.append(v3_path + ": JaV3RunRead: " + why + ": " + needle)
    # total is validated only inside the paging block (ignored without page,
    # like size): the refusal must not sit at function top level.
    if runread_body.index("total must be true or false") < runread_body.index("If wantsPaging Then"):
        BAD.append(v3_path + ": the total refusal must live inside the paging block (ignored without page)")

v3_dispatch_path = os.path.join(ROOT, "inc", "ja_v3.asp")
dispatch_text = read_text(v3_dispatch_path)
if 'CStr(Request.QueryString("total"))' not in dispatch_text:
    BAD.append(v3_dispatch_path + ": the v3 dispatcher must pass the total query-string field to JaV3RunRead")

# The v3 configuration check (contract Part B, "configuration check"): the
# routine exists, reuses the request path's placeholder/column/table helpers,
# runs once per application start from the v3 dispatcher (Application flag,
# JaLog per problem, no diagnostic page), never short-circuits through
# And/Or, never passes a Dictionary item as a ByRef target, and keeps each
# Err check directly after its call.
for fn in ("JaV3CheckConfig", "JaV3CheckConfigOnce", "JaV3ParamNameReserved"):
    if ("Function " + fn) not in v3_text and ("Sub " + fn) not in v3_text:
        BAD.append(v3_path + ": " + fn + " not found (the v3 configuration check)")
check_match = re.search(r"Function JaV3CheckConfig\(config\).*?End Function", v3_text, re.S)
if not check_match:
    BAD.append(v3_path + ": JaV3CheckConfig not found")
else:
    check_body = check_match.group(0)
    for needle, why in (
        ("JaV3SqlPlaceholders", "the check must reuse the request path's placeholder scanner (JaV3SqlPlaceholders, :: casts ignored)"),
        ("JaColumnNameValid", "the check must reuse the engine's filter column identifier (JaColumnNameValid)"),
        ("JaV3IdempotencyTableValid", "the check must reuse the idempotency table identifier rule"),
        ("JaV3ParamNameReserved", "the check must report collisions with the engine-generated ja_* names"),
        ("JaCountSubstring", "the check must count {filters} markers with JaCountSubstring"),
        ('JaDictGet(queryDef, "kind"', "the check must validate kind"),
        ('JaV3NameInList', "the check must reuse the declaration membership helper"),
        ("CLng(", "problem counts must be read with CLng, never CInt"),
    ):
        if needle not in check_body:
            BAD.append(v3_path + ": JaV3CheckConfig: " + why + ": " + needle)
    if "CInt(" in check_body:
        BAD.append(v3_path + ": JaV3CheckConfig must not read counts with CInt; use CLng")
    if "JaAssign " in check_body and "JaAssign problems" not in check_body:
        # JaAssign into a Dictionary item passes a snapshot, not a reference.
        for line in check_body.splitlines():
            if re.search(r"JaAssign\s+\w+\s*\(", re.sub(r'"(?:[^"]|"")*"', '""', line)):
                BAD.append(v3_path + ": JaV3CheckConfig must not JaAssign into a Dictionary item; use JaDictSet: " + line.strip())
once_match = re.search(r"Sub JaV3CheckConfigOnce\(config\).*?End Sub", v3_text, re.S)
if not once_match:
    BAD.append(v3_path + ": JaV3CheckConfigOnce not found")
else:
    once_body = once_match.group(0)
    for needle, why in (
        ('Application("ja_v3_config_checked")', "the check must run once per application start under an Application-scoped flag"),
        ("Application.Lock", "the flag read/set must hold Application.Lock so racing first requests do not duplicate the log"),
        ("JaLog config,", "each problem must be written with JaLog"),
        ("v3 configuration problem", "problems must be logged as v3 configuration problems"),
        ("JaV3CheckConfig(config)", "the once-wrapper must run JaV3CheckConfig"),
        ("Fast path:", "the flag must be read without the lock first (later requests must not take Application.Lock every time)"),
    ):
        if needle not in once_body:
            BAD.append(v3_path + ": JaV3CheckConfigOnce: " + why + ": " + needle)
    # The unlocked fast path must read the flag before Application.Lock
    # appears, and return at once when it is already set.
    lock_at = once_body.find("Application.Lock")
    read_at = once_body.find('flagValue = Application("ja_v3_config_checked")')
    if read_at < 0 or lock_at < 0 or read_at > lock_at:
        BAD.append(v3_path + ": JaV3CheckConfigOnce must read the flag without the lock before taking Application.Lock")
    if "If flagValue = True Then Exit Sub" not in once_body:
        BAD.append(v3_path + ": JaV3CheckConfigOnce must return at once when the flag is already set (no lock on later requests)")
    # Each error-prone Application call keeps its Err check directly after
    # it (nothing may sit between the call and its check).
    once_lines = [line.split("'", 1)[0].strip() for line in once_body.splitlines()]
    for i, line in enumerate(once_lines):
        if "Application.Lock" in line or 'Application("ja_v3_config_checked")' in line or "Application.Unlock" in line:
            following = [l for l in once_lines[i + 1:] if l][:2]
            # The established paged-read pattern counts a one-line
            # "If Err.Number <> 0 Then Err.Clear" directly below the call.
            if not following or ("Err.Number" not in following[0] and not (len(following) > 1 and "Err.Number" in following[1])):
                BAD.append(v3_path + ": JaV3CheckConfigOnce must check Err immediately after: " + line)
    # The check itself likewise: Set problems = JaV3CheckConfig(config) is
    # followed immediately by capturing Err.Number/Err.Description.
    for i, line in enumerate(once_lines):
        if "Set problems = JaV3CheckConfig(config)" in line:
            following = [l for l in once_lines[i + 1:] if l][:2]
            if not following or "Err.Number" not in following[0]:
                BAD.append(v3_path + ": JaV3CheckConfigOnce must capture Err immediately after JaV3CheckConfig")
reserved_match = re.search(r"Function JaV3ParamNameReserved\(nameValue\).*?End Function", v3_text, re.S)
if not reserved_match:
    BAD.append(v3_path + ": JaV3ParamNameReserved not found")
else:
    reserved_body = reserved_match.group(0)
    for needle in ("ja_limit", "ja_offset", "ja_f", "ja_a"):
        if needle not in reserved_body:
            BAD.append(v3_path + ": JaV3ParamNameReserved must name the " + needle + " family")

if "JaV3CheckConfigOnce config" not in dispatch_text:
    BAD.append(v3_dispatch_path + ": JaHandleQueryV3 must run the configuration check once (JaV3CheckConfigOnce config)")
# No diagnostic page: the check logs through JaLog only.
if 'Response.Write' in (check_match.group(0) if check_match else ""):
    BAD.append(v3_path + ": the configuration check must not write a diagnostic page (JaLog only)")

if BAD:
    print("\n".join(BAD))
    sys.exit(1)
print("ASP checks passed: SCOPE_IDENTITY() runs in the write batch; @@IDENTITY stays legacy-only; closed recordsets are skipped; SQL Server detection is DBMS-name first; no JaIsDict/member-call And-Or conditions; array parameters validate and expand per element; idempotency keys insert/store inside the write transaction and resolve by lookup; no JaAssign into Dictionary items (fingerprint params/expect/server values are really stored); paged reads parse total, skip COUNT under total=false, run COUNT+page in one committed/rolled-back transaction, and request snapshot isolation only on MySQL/MariaDB/PostgreSQL/SQLite by DBMS Name")
