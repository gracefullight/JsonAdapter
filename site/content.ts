export interface PageText {
  title: string;
  intro: string;
  paragraphs: string[];
}

export interface Examples {
  [key: string]: string;
}

export interface LocaleContent {
  code: string;
  label: string;
  simulatedNote: string;
  backToIndex: string;
  run: string;
  reset: string;
  running: string;
  request: string;
  response: string;
  output: string;
  errorPrefix: string;
  pages: Record<string, PageText>;
  examples: Examples;
  serverSide: {
    title: string;
    intro: string;
    php: string;
    csharp: string;
    jsp: string;
    asp: string;
    footer: string;
  };
}

const enExamples: Examples = {
  'read-get':
    "const user = await db.query('getUser', { id: 7 });\nreturn user;",
  'read-body':
    "const list = await db.query('listUsers', {}, { body: true, page: 1, size: 3 });\nreturn list;",
  filters:
    "const page = await db.query('listUsers', {}, {\n  filter: [db.where('age', 'gte', 30), db.where('status', 'eq', 'active')],\n  page: 1,\n  size: 3,\n});\nreturn page;",
  paging:
    "const page2 = await db.query('listUsers', {}, { page: 2, size: 5 });\nreturn page2;",
  'paging-total-false':
    "const page = await db.query('listUsers', {}, { page: 1, size: 5, total: false });\nreturn page;",
  keyset:
    "const first = await db.query('listUsersKeyset', {}, { after: null, size: 4 });\nconst second = await db.query('listUsersKeyset', {}, { after: first.page.next, size: 4 });\nreturn second;",
  'keyset-walk':
    "const pages = await db.queryKeysetPages('listUsersKeyset', {}, { size: 5 });\nreturn pages.map((rows) => rows.map((row) => row.id));",
  write:
    "const created = await db.mutate('insertUser', { name: 'New Person', age: 25 });\nconst updated = await db.mutate('updateUser', { id: 1, name: 'Ada Lovelace' });\nreturn { created, updated };",
  batch:
    "const results = await db.batch([\n  { name: 'insertOrder', params: { customer: 'Ada', total: 42 } },\n  {\n    name: 'insertLine',\n    params: { orderId: { $insertId: 0 }, sku: 'A1', qty: 2 },\n    expect: { affected: 1 },\n  },\n]);\nreturn results;",
  'batch-rollback':
    "try {\n  await db.batch([\n    { name: 'insertOrder', params: { customer: 'Ada', total: 42 } },\n    {\n      name: 'insertLine',\n      params: { orderId: { $insertId: 0 }, sku: 'A1', qty: 2 },\n      expect: { affected: 99 },\n    },\n  ]);\n} catch (error) {\n  return { status: error.status, code: error.code, title: error.title, step: error.step };\n}",
  'batch-read':
    "const results = await db.queryAll([\n  { name: 'getUser', params: { id: 7 } },\n  { name: 'listUsers', page: 1, size: 2 },\n  { name: 'insertUser', params: { name: 'Nope', age: 1 } },\n]);\nreturn results;",
  idempotency:
    "const key = db.createIdempotencyKey();\nconst first = await db.mutate('insertOrder', { customer: 'Ada', total: 42 }, { idempotencyKey: key });\nconst replay = await db.mutate('insertOrder', { customer: 'Ada', total: 42 }, { idempotencyKey: key });\nreturn { first, replay };",
  uploads:
    "const file = new File(['not really a png'], 'cat.txt', { type: 'text/plain' });\ntry {\n  return await db.upload(file, { folder: 'images', type: 'image' });\n} catch (error) {\n  return { status: error.status, code: error.code, title: error.title };\n}",
  errors:
    "try {\n  await db.query('missing');\n} catch (error) {\n  return { status: error.status, code: error.code, title: error.title, requestId: error.requestId };\n}",
  'request-ids':
    "const result = await db.query('getUser', { id: 1 }, { requestId: 'demo-1' });\nreturn { rows: result, requestId: result.requestId };",
};

const koExamples: Examples = {
  'read-get':
    "const user = await db.query('getUser', { id: 7 });\nreturn user;",
  'read-body':
    "const list = await db.query('listUsers', {}, { body: true, page: 1, size: 3 });\nreturn list;",
  filters:
    "const page = await db.query('listUsers', {}, {\n  filter: [db.where('age', 'gte', 30), db.where('status', 'eq', 'active')],\n  page: 1,\n  size: 3,\n});\nreturn page;",
  paging:
    "const page2 = await db.query('listUsers', {}, { page: 2, size: 5 });\nreturn page2;",
  'paging-total-false':
    "const page = await db.query('listUsers', {}, { page: 1, size: 5, total: false });\nreturn page;",
  keyset:
    "const first = await db.query('listUsersKeyset', {}, { after: null, size: 4 });\nconst second = await db.query('listUsersKeyset', {}, { after: first.page.next, size: 4 });\nreturn second;",
  'keyset-walk':
    "const pages = await db.queryKeysetPages('listUsersKeyset', {}, { size: 5 });\nreturn pages.map((rows) => rows.map((row) => row.id));",
  write:
    "const created = await db.mutate('insertUser', { name: 'New Person', age: 25 });\nconst updated = await db.mutate('updateUser', { id: 1, name: 'Ada Lovelace' });\nreturn { created, updated };",
  batch:
    "const results = await db.batch([\n  { name: 'insertOrder', params: { customer: 'Ada', total: 42 } },\n  {\n    name: 'insertLine',\n    params: { orderId: { $insertId: 0 }, sku: 'A1', qty: 2 },\n    expect: { affected: 1 },\n  },\n]);\nreturn results;",
  'batch-rollback':
    "try {\n  await db.batch([\n    { name: 'insertOrder', params: { customer: 'Ada', total: 42 } },\n    {\n      name: 'insertLine',\n      params: { orderId: { $insertId: 0 }, sku: 'A1', qty: 2 },\n      expect: { affected: 99 },\n    },\n  ]);\n} catch (error) {\n  return { status: error.status, code: error.code, title: error.title, step: error.step };\n}",
  'batch-read':
    "const results = await db.queryAll([\n  { name: 'getUser', params: { id: 7 } },\n  { name: 'listUsers', page: 1, size: 2 },\n  { name: 'insertUser', params: { name: 'Nope', age: 1 } },\n]);\nreturn results;",
  idempotency:
    "const key = db.createIdempotencyKey();\nconst first = await db.mutate('insertOrder', { customer: 'Ada', total: 42 }, { idempotencyKey: key });\nconst replay = await db.mutate('insertOrder', { customer: 'Ada', total: 42 }, { idempotencyKey: key });\nreturn { first, replay };",
  uploads:
    "const file = new File(['not really a png'], 'cat.txt', { type: 'text/plain' });\ntry {\n  return await db.upload(file, { folder: 'images', type: 'image' });\n} catch (error) {\n  return { status: error.status, code: error.code, title: error.title };\n}",
  errors:
    "try {\n  await db.query('missing');\n} catch (error) {\n  return { status: error.status, code: error.code, title: error.title, requestId: error.requestId };\n}",
  'request-ids':
    "const result = await db.query('getUser', { id: 1 }, { requestId: 'demo-1' });\nreturn { rows: result, requestId: result.requestId };",
};

const enPages: Record<string, PageText> = {
  index: {
    title: 'What it is and when to use it',
    intro:
      'Query your database from the frontend with a single JavaScript file. One client, one wire format, and backend adapters for PHP, Classic ASP, JSP and .NET.',
    paragraphs: [
      'Handle the database from the client without depending on a backend language: one JavaScript file covers the whole request path. Legacy PHP and ASP pages are usually scattered beyond repair — analyzing them takes longer than rebuilding them — this gives those pages a single, uniform entry point.',
      'Quick fixes for small ES5-era sites. The goal is to let a designer ship a frontend-to-backend feature alone. It pairs well with a template engine, and borrows the MyBatis convention: put the queries in the backend, call a method in JavaScript.',
      '“When to use it” is the honest part: the SQL still lives in a server config backed by a real database, and a site’s own auth hook still guards every write. This site simulates that backend in your browser so you can see the client calls, the HTTP they send, and the responses they get — edit any snippet and run it.',
    ],
  },
  setup: {
    title: 'Setup and configure',
    intro:
      'Install the client, then point it at your adapter endpoint with db.configure().',
    paragraphs: [
      'ESM / bundlers: import * as db from "@gracefullight/json-adapter". Script tag: the IIFE build exposes a global db. configure() merges settings — endpoint, uploadEndpoint, headers (an object or a per-request function, handy for a CSRF token), credentials, timeout, logLevel, and a custom fetch.',
      'Without configure(), the endpoint is derived from the directory the script was served from, so the IIFE build keeps working as before. In a bundle there is no detectable script directory, so configure an endpoint first. Every example on this site uses the same pattern: db.configure({ endpoint: "…/json_adapter.php", fetch: simulatedBackend }) with the simulated backend standing in for the real adapter.',
      'A runnable real deployment lives in examples/quickstart-php: two commands with only PHP installed, including this page’s list/add/edit pattern against the real PHP adapter.',
    ],
  },
  read: {
    title: 'Read',
    intro:
      'db.query(name, params, options?) resolves with the rows — the smallest useful call.',
    paragraphs: [
      'A plain read goes out as GET with the named query and its params in the query string, and resolves with the rows array. Pass body: true to send the same read in a POST body instead — for long filter lists that would not fit in a URL, and to keep parameter values out of access logs. It is never automatic.',
      'The server decides read vs write: a query must be declared kind: read in the adapter config (see the server side page). Calling a write query with a read returns 405 wrong_method.',
    ],
  },
  filters: {
    title: 'Filters',
    intro:
      'Filters narrow a read without ever sending SQL or operator characters from the client.',
    paragraphs: [
      'db.where(column, op, value) builds one filter; options.filter takes a list. The server allowlists columns, canonicalizes operators (eq, ne, lt, lte, gt, gte, in, notin, between, like), and binds every value — anything else is refused with 400 bad_request.',
    ],
  },
  paging: {
    title: 'Paging',
    intro:
      'Page paging (page/size) for totals, keyset paging (after) for deep walks.',
    paragraphs: [
      'With page present, db.query resolves with { data, page } and page carries the applied page, size and total. Pass total: false to skip the COUNT entirely: the adapter fetches size + 1 rows and page carries hasMore instead of total — use it when you only need to know whether a next page exists.',
      'For deep pages, declare a keyset (1 to 3 ordered columns) on the server and pass after: null for the first page, then the previous response’s page.next for the next one. Keyset paging adds a row-value condition instead of a growing OFFSET, so rows inserted between pages cannot shift or repeat what you already saw. db.queryKeysetPages walks the whole set for you.',
    ],
  },
  write: {
    title: 'Write',
    intro:
      'db.mutate(name, params, options?) runs one server-defined write; an INSERT also reports insertId.',
    paragraphs: [
      'Writes are POST JSON bodies with no client filters; the WHERE clause belongs to the server-side query definition. An update answers { affected }, an insert answers { affected, insertId } — but only when the statement itself inserted and the database reported an id (never a stale id from an earlier statement).',
      'Every write needs an auth hook on the server; the adapter refuses writes with 403 while none is configured. See the quickstart’s config.php for where your session check goes.',
    ],
  },
  batch: {
    title: 'Batch write and batch read',
    intro:
      'db.batch runs writes in one transaction — all or nothing. db.queryAll reads in one round trip, entries independent.',
    paragraphs: [
      'db.batch(steps) runs 1 to 50 write steps in ONE database transaction. A step may declare expect: { affected: n } (a mismatch rolls everything back with 409 batch_failed and the error’s step names the failing step), and a parameter may be { $insertId: k } to bind an earlier step’s insert id.',
      'db.queryAll(entries) sends 1 to 20 reads in one round trip. There is no transaction across entries: each resolves as { status, body } — the read’s success body on 200, that entry’s problem body otherwise — and one entry failing does not stop the others. The second example rolls a batch back on purpose.',
    ],
  },
  idempotency: {
    title: 'Idempotency keys',
    intro:
      'Retry a write whose outcome you do not know — safely, with the same key.',
    paragraphs: [
      'db.createIdempotencyKey() makes a fresh key; passing it as options.idempotencyKey sends an Idempotency-Key header. If the client times out after the server already committed, retrying with the same key answers the stored result — with replayed: true — instead of inserting a second row. The client never retries on its own.',
      'The server must have an idempotency table configured for the write’s connection; without it a keyed write is refused with 400 and nothing runs. The same key with different parameters answers 409 idempotency_mismatch and never returns the stored body.',
    ],
  },
  uploads: {
    title: 'Uploads',
    intro:
      'db.upload(file, { folder, type? }) posts multipart form data; the server-side policy decides everything.',
    paragraphs: [
      'The client sends file, folder and an optional type hint — and nothing else is trusted: the adapter measures the real size, sniffs the real content type, checks the extension against the configured rule group, generates the stored name, and ignores any client-claimed size or dimensions.',
      'On this site the simulated backend is configured to refuse the example file, so you see the real refusal shape: 415 unsupported_type, "Unsupported type". Over-size files answer 413 too_large the same way. A successful upload answers 201 with file, folder, size (and path when upload tracking is configured — claim it later with the uploads option on mutate/batch).',
    ],
  },
  errors: {
    title: 'Errors and request ids',
    intro:
      'Every failure rejects with JsonAdapterError; every response carries an X-Request-Id.',
    paragraphs: [
      'A non-2xx response fills error.status, error.code, error.title and error.detail from the RFC 9457 problem body (bad_request, unknown_query, wrong_method, forbidden, batch_failed, idempotency_mismatch, …); transport failures use status 0 with network_error, timeout, aborted or bad_response.',
      'Every v3 response carries X-Request-Id, exposed as result.requestId / error.requestId. Pass requestId in any call’s options to send your own (1 to 64 chars of A-Z a-z 0-9 . _ -): the server echoes a valid value in the response header and in every server log line for the request, so a failed request matches its log lines by the id alone.',
    ],
  },
  server: {
    title: 'The server side',
    intro:
      'Each adapter’s config declares the same v3 queries: kind, connection, SQL, params.',
    paragraphs: [
      'The client never sends SQL, a host, or a query type. The server allowlist below is the whole surface: a name, a kind, a connection, fixed SQL with :name placeholders, the allowed parameter names, allowed filter columns, and — for keyset — the ordered keyset columns. The same definition in the four adapters’ idioms:',
    ],
  },
};

const koPages: Record<string, PageText> = {
  index: {
    title: '이게 뭐고, 언제 쓰나요?',
    intro:
      '하나의 JavaScript 파일으로 프론트엔드에서 데이터베이스까지 조회합니다. 클라이언트와 요청 규격은 하나이고, 백엔드 어댑터는 PHP·Classic ASP·JSP·.NET을 대상으로 합니다.',
    paragraphs: [
      'Client단에서 Backend Language에 종속되지 않고 하나의 JavaScript 소스만으로 Database까지를 다룰 수 있습니다. legacy php나 asp 코드들은 아주 중구난방하게 되어있는데 (개발 기간보다 분석이 더 오래걸리는) 이걸 해결할 수 있습니다.',
      'ES5 이하의 자잘한 홈페이지 튜닝 이슈를 빠르게 쳐낼 수 있습니다. Frontend - Backend를 디자이너도 혼자 처리할 수 있게 하는 게 목적입니다. 템플릿 엔진과 함께라면 더 빠른 개발 속도를 낼 수 있습니다. Mybatis의 형식을 차용해 XML에 쿼리만 넣고 JS의 메소드 호출하면 됩니다.',
      '솔직히 말하면 SQL은 여전히 실제 데이터베이스를 뒷받침하는 서버 설정에 살고 있고, 사이트 자체의 인증 훅이 모든 쓰기를 여전히 지킵니다. 이 사이트는 그 백엔드를 브라우저 안에서 흉내 내어 클라이언트 호출과 그 호출이 보내는 HTTP, 그리고 받는 응답을 보여 줍니다. 어떤 스니펫이든 고쳐서 실행해 볼 수 있습니다.',
    ],
  },
  setup: {
    title: '설치와 설정',
    intro:
      '클라이언트를 설치하고 db.configure()로 어댑터 엔드포인트를 가리킵니다.',
    paragraphs: [
      'ESM/번들러에서는 import * as db from "@gracefullight/json-adapter"를 쓰고, script 태그에서는 IIFE 빌드가 전역 db를 노출합니다. configure()는 설정을 병합합니다. endpoint, uploadEndpoint, headers(객체 또는 요청마다 호출되는 함수 — CSRF 토큰을 실어 보낼 때 유용합니다), credentials, timeout, logLevel, 커스텀 fetch가 있습니다.',
      'configure()를 호출하지 않으면 엔드포인트는 스크립트가 서빙된 디렉터리에서 유도되므로 IIFE 빌드는 예전처럼 동작합니다. 번들에는 감지할 스크립트 디렉터리가 없으니 엔드포인트를 먼저 설정하세요. 이 사이트의 모든 예시는 같은 패턴을 씁니다. db.configure({ endpoint: "…/json_adapter.php", fetch: simulatedBackend }) — 실제 어댑터 대신 시뮬레이션 백엔드가 들어간 것입니다.',
      '실제 배포를 그대로 실행할 수 있는 예시는 examples/quickstart-php에 있습니다. PHP만 설치하면 두 명령으로 실행됩니다. 이 페이지의 목록/추가/편집 패턴이 실제 PHP 어댑터를 상대로 동작합니다.',
    ],
  },
  read: {
    title: '읽기',
    intro:
      'db.query(name, params, options?)는 행을 바로 해결(resolve)하는 가장 작은 호출입니다.',
    paragraphs: [
      '일반 읽기는 명명 쿼리와 파라미터를 쿼리 스트링에 실어 GET으로 나가고 행 배열로 해결됩니다. body: true를 주면 같은 읽기를 POST 본문으로 보냅니다. URL에 다 들어가지 않는 긴 필터 목록이나, 파라미터 값을 액세스 로그에 남기지 않으려는 경우에 쓰입니다. 자동으로는 절대 전환되지 않습니다.',
      '읽기와 쓰기는 서버가 결정합니다. 쿼리는 어댑터 설정에서 kind: read로 선언되어야 합니다(서버 쪽 페이지 참고). 쓰기 쿼리를 읽기처럼 호출하면 405 wrong_method가 돌아옵니다.',
    ],
  },
  filters: {
    title: '필터',
    intro:
      '필터는 클라이언트에서 SQL이나 연산자 문자를 절대 보내지 않고 읽기를 좁힙니다.',
    paragraphs: [
      'db.where(column, op, value)가 필터 하나를 만들고, options.filter가 목록을 받습니다. 서버가 열을 허용 목록으로 제한하고 연산자를 정규화(eq, ne, lt, lte, gt, gte, in, notin, between, like)하며 모든 값을 바인딩합니다. 그 밖의 것은 400 bad_request로 거부됩니다.',
    ],
  },
  paging: {
    title: '페이징',
    intro:
      '합계가 필요하면 페이지 페이징(page/size), 깊은 순회에는 키셋 페이징(after)을 씁니다.',
    paragraphs: [
      'page가 있으면 db.query는 { data, page }로 해결되고 page에는 적용된 page, size, total이 담깁니다. total: false를 주면 COUNT를 통째로 건너뜁니다. 어댑터가 size + 1행을 가져오고 page에는 total 대신 hasMore가 담깁니다. 다음 페이지가 있는지만 알면 될 때 쓰세요.',
      '깊은 페이지에는 서버에서 키셋(1~3개의 정렬된 열)을 선언하고 after: null로 첫 페이지를, 직전 응답의 page.next로 다음 페이지를 요청합니다. 키셋 페이징은 커지는 OFFSET 대신 row-value 조건을 더하므로, 페이지 사이에 삽입된 행이 이미 본 행을 밀거나 반복하지 않습니다. db.queryKeysetPages가 전체를 순회해 줍니다.',
    ],
  },
  write: {
    title: '쓰기',
    intro:
      'db.mutate(name, params, options?)는 서버가 정의한 쓰기 하나를 실행하고, INSERT는 insertId도 알려 줍니다.',
    paragraphs: [
      '쓰기는 POST JSON 본문으로 나가며 클라이언트 필터는 받지 않습니다. WHERE 절은 서버 쪽 쿼리 정의에 속합니다. 업데이트는 { affected }를, 삽입은 { affected, insertId }를 답합니다. 단, 문장 자체가 삽입이었고 데이터베이스가 아이디를 알려 줬을 때만 그렇습니다. 이전 문장의 낡은 아이디는 절대 보고되지 않습니다.',
      '모든 쓰기에는 서버의 인증 훅이 필요합니다. 훅이 설정되지 않은 동안 어댑터는 쓰기를 403으로 거부합니다. 세션 검사가 어디에 들어가는지는 quickstart의 config.php를 참고하세요.',
    ],
  },
  batch: {
    title: '배치 쓰기와 배치 읽기',
    intro:
      'db.batch는 쓰기를 하나의 트랜잭션으로 실행합니다. 전부 아니면 전무입니다. db.queryAll은 한 번의 왕복으로 읽되 항목은 서로 독립입니다.',
    paragraphs: [
      'db.batch(steps)는 1~50단계의 쓰기를 하나의 데이터베이스 트랜잭션으로 실행합니다. 단계는 expect: { affected: n }을 선언할 수 있고(다르면 전체가 롤백되어 409 batch_failed가 돌아오며, 오류의 step이 실패한 단계를 가리킵니다), 파라미터에는 { $insertId: k }를 넣어 이전 단계의 insertId를 바인딩할 수 있습니다.',
      'db.queryAll(entries)는 1~20개의 읽기를 한 번의 왕복으로 보냅니다. 항목 사이에 트랜잭션은 없습니다. 각 항목은 { status, body }로 해결되는데, 200이면 읽기 성공 본문이고 그 외에는 해당 항목의 문제 본문입니다. 한 항목이 실패해도 다른 항목은 계속 실행됩니다. 두 번째 예시는 배치를 일부러 롤백해 봅니다.',
    ],
  },
  idempotency: {
    title: '멱등성 키',
    intro: '결과를 알 수 없는 쓰기를 다시 시도합니다. 같은 키로 안전하게요.',
    paragraphs: [
      'db.createIdempotencyKey()가 새 키를 만들고, options.idempotencyKey로 넘기면 Idempotency-Key 헤더가 실립니다. 클라이언트 타임아웃이 서버 커밋 뒤에 발생했다면 같은 키로 다시 시도해 저장된 결과를 replayed: true와 함께 받을 수 있습니다. 두 번째 행은 삽입되지 않습니다. 클라이언트는 스스로 재시도하지 않습니다.',
      '서버에는 해당 쓰기 연결에 멱등성 테이블이 설정되어 있어야 합니다. 없으면 키 있는 쓰기는 400으로 거부되고 아무것도 실행되지 않습니다. 같은 키에 다른 파라미터면 409 idempotency_mismatch가 돌아오고 저장된 본문은 절대 반환되지 않습니다.',
    ],
  },
  uploads: {
    title: '업로드',
    intro:
      'db.upload(file, { folder, type? })는 multipart 폼 데이터를 보냅니다. 모든 정책은 서버 쪽이 정합니다.',
    paragraphs: [
      '클라이언트는 file, folder, 선택적 type 힌트만 보냅니다. 그리고 다른 무엇도 신뢰되지 않습니다. 어댑터가 실제 크기를 재고 실제 콘텐츠 타입을 스니핑하며 확장자를 설정된 규칙 그룹과 대조하고 저장 이름을 스스로 만들며, 클라이언트가 주장한 크기나 치수는 무시합니다.',
      '이 사이트에서는 시뮬레이션 백엔드가 예시 파일을 거부하도록 설정되어 있어 실제 거부 모양을 볼 수 있습니다. 415 unsupported_type, "Unsupported type"입니다. 너무 큰 파일은 같은 방식으로 413 too_large를 받습니다. 성공한 업로드는 201과 함께 file, folder, size를 답합니다. 업로드 트래킹이 설정되어 있으면 path도 함께 오고, 나중에 mutate/batch의 uploads 옵션으로 청구할 수 있습니다.',
    ],
  },
  errors: {
    title: '오류와 요청 아이디',
    intro:
      '모든 실패는 JsonAdapterError로 거부되고, 모든 응답은 X-Request-Id를 실어 옵니다.',
    paragraphs: [
      '2xx가 아닌 응답은 RFC 9457 문제 본문에서 error.status, error.code, error.title, error.detail을 채웁니다(bad_request, unknown_query, wrong_method, forbidden, batch_failed, idempotency_mismatch 등). 전송 실패는 status 0에 network_error, timeout, aborted, bad_response를 씁니다.',
      '모든 v3 응답은 X-Request-Id를 실어 오며 result.requestId / error.requestId로 노출됩니다. 어떤 호출의 옵션이든 requestId를 넘기면 직접 보낼 수 있습니다(1~64자, A-Z a-z 0-9 . _ -). 서버는 유효한 값을 응답 헤더와 해당 요청의 모든 서버 로그 라인에 그대로 에코하므로, 실패한 요청을 로그 줄과 아이디 하나로 맞출 수 있습니다.',
    ],
  },
  server: {
    title: '서버 쪽',
    intro:
      '각 어댑터의 설정은 같은 v3 쿼리를 선언합니다. kind, connection, SQL, params.',
    paragraphs: [
      '클라이언트는 SQL도, host도, 쿼리 타입도 보내지 않습니다. 아래 서버 허용 목록이 전체 표면입니다. 이름, kind, connection, :name 플레이스홀더만 있는 고정 SQL, 허용 파라미터 이름, 허용 필터 열, 그리고 키셋의 경우 정렬된 키셋 열이 있습니다. 같은 정의를 네 어댑터의 문법으로 나란히 보여 줍니다.',
    ],
  },
};

export const en: LocaleContent = {
  code: 'en',
  label: 'English',
  simulatedNote:
    'Simulated backend — no real database is behind this site. The real client (src/) runs in your browser against an in-browser simulation of protocol v3. See the backend contract and the real adapters (PHP, .NET, JSP, Classic ASP).',
  backToIndex: 'All pages',
  run: 'Run',
  reset: 'Reset code',
  running: 'Running…',
  request: 'Request',
  response: 'Response',
  output: 'Output',
  errorPrefix: 'Error',
  pages: enPages,
  examples: enExamples,
  serverSide: {
    title: 'The same query, in four config idioms',
    intro:
      'One v3 query definition — listUsers, a read with filters — written the PHP, .NET, JSP and Classic ASP way. Names and values are identical; only the config syntax differs.',
    php: `'listUsers' => [
    'kind' => 'read',
    'connection' => 'main',
    'sql' => 'SELECT id, name, age, status FROM users WHERE {filters} ORDER BY id',
    'params' => [],
    'filters' => ['id', 'name', 'age', 'status'],
],`,
    csharp: `"listUsers": {
  "Kind": "read",
  "Connection": "main",
  "Sql": "SELECT id, name, age, status FROM users WHERE {filters} ORDER BY id",
  "Params": [],
  "Filters": ["id", "name", "age", "status"]
}`,
    jsp: `"listUsers": {
  "kind": "read",
  "connection": "main",
  "sql": "SELECT id, name, age, status FROM users WHERE {filters} ORDER BY id",
  "params": [],
  "filters": ["id", "name", "age", "status"]
}`,
    asp: `queries3.Add "listUsers", JaV3QueryDef( _
    "read", "main", _
    "SELECT id, name, age, status FROM users WHERE {filters} ORDER BY id", _
    Array(), Array("id", "name", "age", "status"))`,
    footer:
      'Every adapter validates its v3 definitions ahead of requests (the configuration check reports each problem as a plain sentence). Deploy the client and the server files together: an old 2.x client against a new server receives v3 responses.',
  },
};

export const ko: LocaleContent = {
  code: 'ko',
  label: '한국어',
  simulatedNote:
    '시뮬레이션 백엔드 — 이 사이트 뒤에는 실제 데이터베이스가 없습니다. 실제 클라이언트(src/)가 브라우저 안의 프로토콜 v3 시뮬레이션을 상대로 실행됩니다. 백엔드 계약과 실제 어댑터(PHP, .NET, JSP, Classic ASP)를 참고하세요.',
  backToIndex: '모든 페이지',
  run: '실행',
  reset: '코드 초기화',
  running: '실행 중…',
  request: '요청',
  response: '응답',
  output: '출력',
  errorPrefix: '오류',
  pages: koPages,
  examples: koExamples,
  serverSide: {
    title: '같은 쿼리, 네 가지 설정 문법',
    intro:
      '하나의 v3 쿼리 정의 — 필터를 받는 읽기 쿼리 listUsers — 를 PHP, .NET, JSP, Classic ASP 문법으로 썼습니다. 이름과 값은 동일하고 설정 문법만 다릅니다.',
    php: `'listUsers' => [
    'kind' => 'read',
    'connection' => 'main',
    'sql' => 'SELECT id, name, age, status FROM users WHERE {filters} ORDER BY id',
    'params' => [],
    'filters' => ['id', 'name', 'age', 'status'],
],`,
    csharp: `"listUsers": {
  "Kind": "read",
  "Connection": "main",
  "Sql": "SELECT id, name, age, status FROM users WHERE {filters} ORDER BY id",
  "Params": [],
  "Filters": ["id", "name", "age", "status"]
}`,
    jsp: `"listUsers": {
  "kind": "read",
  "connection": "main",
  "sql": "SELECT id, name, age, status FROM users WHERE {filters} ORDER BY id",
  "params": [],
  "filters": ["id", "name", "age", "status"]
}`,
    asp: `queries3.Add "listUsers", JaV3QueryDef( _
    "read", "main", _
    "SELECT id, name, age, status FROM users WHERE {filters} ORDER BY id", _
    Array(), Array("id", "name", "age", "status"))`,
    footer:
      '모든 어댑터는 요청 전에 v3 정의를 검증합니다(설정 검사가 문제마다 평문으로 보고합니다). 클라이언트와 서버 파일을 함께 배포하세요. 새 서버에 옛 2.x 클라이언트를 쓰면 v3 응답을 받습니다.',
  },
};

export const locales: Record<string, LocaleContent> = { en, ko };
