# JsonAdapter

**[English](README.md) | 한국어**

하나의 JavaScript 파일으로 프론트엔드에서 데이터베이스까지 조회합니다. 클라이언트와
요청 규격은 하나이고, 백엔드 어댑터는 PHP·Classic ASP·JSP·.NET을 대상으로 합니다.

- **데모 사이트:** <https://gracefullight.dev/json-adapter/> — 모든 클라이언트 호출을
  편집하고 실행해 볼 수 있는 예시로 보여 줍니다. 뒤에는 실제 데이터베이스가 없는
  시뮬레이션 백엔드가 명확히 표시되어 있습니다. 소스는 [`site/`](site/)에 있습니다.
- **빠른 시작:** [`examples/quickstart-php/`](examples/quickstart-php/) — 두 명령으로
  실행할 수 있는 최소 PHP + SQLite 사이트입니다.

- [설치](#설치)
- [3.0 API](#30-api)
- [2.x에서 옮기기](#2x에서-옮기기)
- [바로 쓰기](#바로-쓰기)
- [요청이 향하는 경로](#요청이-향하는-경로)
- [API](#api)
  - [db.get](#dbget)
  - [db.post](#dbpost)
  - [db.put](#dbput)
  - [db.delete](#dbdelete)
  - [db.filter](#dbfilter)
  - [db.promise](#dbpromise)
  - [db.file.upload](#dbfileupload)
  - [db.fill](#dbfill)
  - [db.format.innerJoin](#dbformatinnerjoin)
  - [db.setLogLevel / db.getLogLevel](#dbsetloglevel--dbgetloglevel)
  - [db.debug / db.log](#dbdebug--dblog)
- [deferred 객체](#deferred-객체)
- [요청 규격](#요청-규격)
- [백엔드 어댑터](#백엔드-어댑터)
- [브라우저 지원](#브라우저-지원)
- [저장소의 파일](#저장소의-파일)
- [jQuery 버전에서 옮기기](#jquery-버전에서-옮기기)
- [개발](#개발)

## 이건 뭐죠?

* Client단에서 Backend Language에 종속되지 않고 하나의 JavaScript 소스만으로 Database까지를 다룰 수 있습니다.
* legacy php나 asp 코드들은 아주 중구난방하게 되어있는데 (개발 기간보다 분석이 더 오래걸리는) 이걸 해결할 수 있습니다.
* ES5 이하의 자잘한 홈페이지 튜닝 이슈를 빠르게 쳐낼 수 있습니다.
* Frontend - Backend를 디자이너도 혼자 처리할 수 있게 하는 게 목적입니다.
* 템플릿 엔진과 함께라면 더 빠른 개발 속도를 낼 수 있습니다.
* Mybatis의 형식을 차용해 XML에 쿼리만 넣고 JS의 메소드 호출하면 됩니다.

JsonAdapter 2.0은 jQuery를 요구하지 않습니다. 요청은 `fetch`와 native promise로
처리되고, public API의 jQuery-style 모양은 그대로 유지했습니다.

## 설치

패키지는 아직 npm에 없습니다: 범위 없는 `json-adapter` 이름은 다른 패키지가
쓰고 있습니다. 배포 전까지는 GitHub에서 설치하세요(설치 중에 빌드가 실행되어
그 후에는 `dist/`가 있습니다):

``` bash
npm install github:gracefullight/json-adapter
```

배포 후에는:

``` bash
npm install @gracefullight/json-adapter
```

ESM / 번들러:

``` js
import * as db from '@gracefullight/json-adapter';

// 필요한 메소드만 가져와도 됩니다
import { get, filter } from '@gracefullight/json-adapter';
```

CommonJS:

``` js
const db = require('@gracefullight/json-adapter');
```

스크립트 태그 (번들러 없이). IIFE 빌드가 전역 `db`를 노출합니다:

``` html
<script src="/common/adapter/json-adapter.js"></script>
<script>
  db.query('getUser', { id: 1 }).then(function (rows) {
    console.log(rows);
  });
</script>
```

`dist/`는 `npm run build`가 생성하며 패키지에 함께 배포됩니다. 저장소에는
커밋되지 않습니다.

CDN 빌드도 같은 방식으로 동작하지만, 요청 경로는 스크립트 자신의 디렉터 기준으로
정해집니다([요청이 향하는 경로](#요청이-향하는-경로)). CDN에 올려두면 백엔드에
도달할 수 없으므로 own origin에서 서빙하세요.

## 3.0 API

3.0 API는 backend 기본값이 된 protocol v3(`X-JA-Version: 3` 또는 헤더 없음)를 사용하는
promise 기반 API입니다. 2.x API 옆에 나란히 있으며, 2.x는 바뀌지 않고 그대로 동작하되
이제 v2를 유지하기 위해 `X-JA-Version: 2`를 보냅니다. 요청 규격은
[docs/backend-contract.md](docs/backend-contract.md)의 Part B를 참고하세요.

``` js
import * as db from '@gracefullight/json-adapter';

db.configure({
  endpoint: '/common/adapter/json_adapter.php',
  uploadEndpoint: '/common/adapter/upload.php', // 선택
  headers: () => ({ 'X-CSRF-Token': document.querySelector('meta[name=csrf]').content }),
  credentials: 'same-origin',   // 기본값
  timeout: 10000,              // 선택, ms
  logLevel: 'warn',            // 선택
});

// 일반 조회: row 배열로 resolve됩니다
const user = await db.query('getUser', { id: 7 });

// filter와 페이징을 쓰는 조회: { data, page }로 resolve됩니다
const { data, page } = await db.query(
  'listUsers',
  { status: 'active' },
  {
    filter: [db.where('age', 'gte', 18), { column: 'name', op: 'like', value: 'A%' }],
    page: 1,
    size: 20,
  },
);

// 본문 조회: 쿼리 문자열 대신 POST 본문으로 같은 조회를 보냅니다 — URL에
// 들어가지 않는 긴 filter 목록용이고, 파라미터 값이 접근 로그에 남지 않습니다.
// 명시적인 opt-in이며 응답은 변하지 않습니다.
const big = await db.query('listUsers', {}, { body: true, filter: manyFilters, page: 1, size: 20 });

// 배치 조회: 여러 조회를 한 번의 왕복으로 실행합니다. 항목은 서로 독립적이며
// (항목 간 트랜잭션 없음) 각 결과마다 자체 status를 가집니다
const [userResult, listResult] = await db.queryAll([
  { name: 'getUser', params: { id: 7 } },
  { name: 'listUsers', params: {}, page: 1, size: 20 },
]);

// 쓰기
const { affected, insertId } = await db.mutate('updateUser', { id: 7, name: 'Grace' });

// 배치: 여러 쓰기를 하나의 데이터베이스 트랜잭션으로 실행 — 전부 아니면 전무
const [order, line] = await db.batch([
  { name: 'insertOrder', params: { customer: 'Ada', total: 42 } },
  {
    name: 'insertLine',
    // $insertId는 이전 단계의 insert id에 바인딩되고, expect는 영향받는 행 수가
    // 다르면 배치 전체를 롤백합니다
    params: { orderId: { $insertId: 0 }, sku: 'A1', qty: 2 },
    expect: { affected: 1 },
  },
]);

// 멱등 쓰기: 같은 키로 재시도하면 두 번째 행을 만들지 않고 저장된 결과를 받습니다
// (결과에 `replayed`가 붙습니다)
const key = db.createIdempotencyKey();
const created = await db.mutate('insertOrder', { customer: 'Ada' }, { idempotencyKey: key });

// File, Blob 또는 <input type="file"> 요소 업로드
const stored = await db.upload(fileInput, {
  folder: 'images',
  type: 'image',
  onProgress: ({ percent }) => console.log(percent + '%'),
});

// 에러 처리
try {
  await db.query('missing');
} catch (error) {
  if (error instanceof db.JsonAdapterError) {
    // error.status, error.code, error.title, error.detail, error.response
  }
}
```

| 호출 | 용도 |
| --- | --- |
| `db.configure(options)` | 설정을 병합하고 현재 값을 반환: `endpoint`, `uploadEndpoint`, `headers`(객체 또는 요청마다 실행되는 함수), `credentials`, `timeout`, `logLevel`, `fetch` |
| `db.query<T>(name, params?, options?)` | 조회; `options`: `filter`, `page`, `size`, `total`, `body`, `signal`, `timeout`. `body: true`는 조회를 POST 본문으로 보내며(자동 전환 없음) |
| `db.queryAll(entries, options?)` | 1–20개 조회를 한 번의 왕복으로 실행; 항목별 `{ status, body }` 결과 배열로 순서대로 resolve. 항목: `{ name, params?, filter?, page?, size?, total? }` |
| `db.mutate(name, params?, options?)` | 쓰기; `options`: `signal`, `timeout`, `idempotencyKey` |
| `db.batch(steps, options?)` | 1–50개의 쓰기 단계를 하나의 트랜잭션으로 실행; 단계별 결과 배열로 resolve. 단계: `{ name, params?, expect? }`; 파라미터 값은 `{ $insertId: k }` 가능. `options`에 같은 `idempotencyKey` 가능 |
| `db.createIdempotencyKey()` | `options.idempotencyKey`용 새 난수 멱등 키(`crypto.randomUUID()`에 fallback 포함) |
| `db.upload(file, { folder, type?, signal?, onProgress? })` | multipart 업로드 |
| `db.where(column, op, value)` | filter 객체 하나를 만듭니다 |
| `db.JsonAdapterError` | 모든 v3 호출의 rejection 타입 |

페이징(`page`/`size`)은 `{ data, page }`로 resolve됩니다. 기본값에서는 `page`에
`total`(쿼리와 필터에 맞는 전체 행 수)도 함께 오며, 페이지 행과 같은 트랜잭션에서 계산되어
동시 쓰기가 행과 어긋나게 만들 수 없습니다(MySQL/MariaDB, PostgreSQL, SQLite에서는
snapshot 격리 수준; SQL Server 등 다른 데이터베이스에서는 기본 격리 수준을 유지하므로
동시 쓰기 아래에서 `total`이 여전히 어긋날 수 있습니다). COUNT 자체를 건너뛰려면
`total: false`를 넘기세요. 어댑터가 `size + 1`행을 가져와 최대 `size`행만 반환하고,
`page`에는 `total` 대신 `hasMore`가 실립니다. 다음 페이지 존재 여부만 알면 될 때 사용하고,
정확한 합계가 필요 없으면 SQL Server에서도 이 쪽을 권장합니다. `Page` 타입은 두 필드를
그에 맞게 optional로 표시하며, 기본 요청은 변하지 않습니다.

`configure` 없이도 엔드포인트는 스크립트가 서빙된 디렉터리에서 정해지므로 IIFE
빌드는 이전처럼 동작합니다. ESM/CJS 번들에는 감지할 script 디렉터리가 없으므로 먼저
엔드포인트를 설정해야 하며, 그렇지 않으면 `query`, `mutate`, `batch`, `upload`가 이를 설명하는
`JsonAdapterError`로 reject합니다.

`JsonAdapterError`는 `status`, `code`, `title`, `detail`, `requestId`, `response`를
가집니다. non-2xx 응답이면 RFC 9457 problem details 본문에서 이 값들을 채우고,
전송 실패는 `status` `0`에 `network_error`, `timeout`, `aborted`, `bad_response`
중 하나의 `code`를 사용합니다.

모든 v3 응답은 `X-Request-Id` 헤더를 포함하고, 결과와 오류는 이를
`requestId`로 노출합니다(일반 조회에서는 행 배열에 붙습니다). 어느 호출의
옵션에든 `requestId`를 넘기면 자신의 값을 보낼 수 있습니다(1~64자,
`A-Z a-z 0-9 . _ -`): 서버는 유효한 값을 응답 헤더와 해당 요청의 모든 서버
로그 라인에 그대로 에코하므로 실패한 요청을 로그 줄과 id만으로 매칭할 수
있고, 그 외 값은 무시하고 생성된 id를 답합니다. 헤더를 읽을 수 없으면
`requestId`는 `undefined`입니다. 다른 origin인 경우 응답 헤더를
`Access-Control-Expose-Headers: X-Request-Id`로 노출하고 `X-Request-Id`도
`X-JA-Version`과 함께 `Access-Control-Allow-Headers`에 허용해야 합니다.

`mutate`/`batch`의 `idempotencyKey` 옵션은 `Idempotency-Key` 헤더를 보냅니다:
서버가 이미 커밋한 뒤 클라이언트가 시간 초과로 실패했다면, 호출자가 같은 키로
재시도해 두 번째 삽입 대신 저장된 결과를 받습니다(결과에 `replayed: true`가
붙습니다). 서버 쪽에서는 쓰기 연결에 멱등 테이블이 설정되어 있어야 하며
(계약 B.2.4 참고), 클라이언트는 자동으로 재시도하지 않습니다. 다른 origin인
경우 `Idempotency-Key`도 `X-JA-Version`과 함께
`Access-Control-Allow-Headers`에 허용해야 합니다.

조회는 POST 본문으로 보낼 수도 있고(`query`의 `body: true`, 계약 B.2.5),
여러 조회를 한 번의 왕복으로 묶을 수도 있습니다(`queryAll`, 계약 B.2.6).
본문 조회는 명시적인 opt-in입니다. 클라이언트가 스스로 전환하지 않으므로
호출자가 본문 조회를 요청하지 않는 한 이전 서버에서도 계속 동작하고, 응답은
GET 조회와 정확히 같습니다. `queryAll` 항목은 서로 독립적입니다(항목 간
트랜잭션 없음). 각 항목은 `{ status, body }`로 resolve되며 — 200이면 성공
본문, 그 외에는 해당 항목의 problem 본문 — 한 항목이 실패해도 다른 항목은
계속 실행됩니다. 인증 훅은 이제 GET뿐 아니라 POST로 도착하는 조회도 보게
됩니다. 훅은 operation이 `read`로 호출되므로, 훅은 HTTP 메서드가 아니라
operation을 기준으로 키를 잡아야 합니다.

### 공용 쿼리 매니페스트와 타입이 정해진 조회

둘 이상의 어댑터를 쓰거나(또는 어댑터를 옮기는 사이트가) 같은 v3 쿼리를
각 어댑터의 설정 문법으로 다시 쓸 필요는 없습니다. **쿼리 매니페스트**
(계약 B.3.2)는 v3 정의만 담는 하나의 중립 JSON 파일입니다(`queries`:
각 쿼리의 `kind`, `connection`, `sql`, `params`, `server_params`,
`array_params`, `filters`, `keyset`, `timeout`).
[docs/query-manifest.schema.json](docs/query-manifest.schema.json)의 JSON
Schema로 검증합니다. 비밀 정보는 담지 않습니다. connection은 이름으로
지정하고, connection string과 자격 증명, 업로드와 멱등 설정은 지금처럼
각 어댑터의 설정에 둡니다. 어댑터마다 하나의 설정(PHP `v3.manifest`,
.NET `V3.Manifest`, JSP `queryManifest`, Classic ASP `query_manifest`)으로
파일을 가리키면 그 어댑터가 쿼리를 거기서 불러옵니다. 인라인 쿼리는
매니페스트와 함께 계속 동작합니다. 양쪽에 모두 선언된 이름은 설정 검사가
보고하고 `500 server_error`로 답합니다. 매니페스트가 없거나 파싱할 수
없으면 검사가 보고하고 매니페스트 쿼리만 사용할 수 없게 됩니다.

```sh
# 매니페스트에서 TypeScript 타입을 생성합니다(런타임 의존성 없음)
npx json-adapter-gen-types queries.manifest.json queries.d.ts
# 또는: node bin/json-adapter-gen-types.mjs queries.manifest.json queries.d.ts
```

생성기는 쿼리마다 항목 하나를 씁니다. kind, 클라이언트 파라미터 이름
(서버 파라미터 제외, 배열 파라미터는 배열로 타입 지정), 필터 수용 여부와
그 컬럼, keyset 페이징 지원 여부를 담습니다. 매니페스트 쿼리는 선택적으로
**타입 힌트**를 선언할 수 있습니다. `param_types`(파라미터 이름 →
단순 스칼라 타입 이름 `string`, `number`, `boolean`)와 조회용 `row`
(결과 컬럼 → 같은 타입)이고, 생성된 타입이 이를 사용합니다. 힌트가
없으면 파라미터는 스칼라, 행은 레코드입니다. 어댑터는 힌트를 런타임에
무시합니다.

생성된 테이블이 있으면 타입이 정해진 진입점이 잘못된 쿼리 이름, 빠진
파라미터, 여분의 파라미터, 배열 파라미터에 보낸 스칼라를 컴파일타임에
거부하고, 행 모양이 선언됐을 때 조회 행에 타입을 붙입니다.

```ts
import * as db from '@gracefullight/json-adapter';
import type { JsonAdapterQueries } from './queries.d.ts';

const typed = db.createTypedClient<JsonAdapterQueries>();
const users = await typed.query('getUser', { id: 7 }); // 행은 { id: number; name: string; ... }
await typed.mutate('insertUser', { name: 'Ada', age: 36, status: 'active' });
await typed.batch([{ name: 'insertUser', params: { name: 'Ada', age: 36, status: 'active' } }]);
await typed.queryAll([{ name: 'getUser', params: { id: 7 } }]);
const filter = typed.where('listUsers', 'age', 'gte', 18); // 선언된 컬럼만 허용
```

| 호출 | 용도 |
| --- | --- |
| `db.createTypedClient<Q>()` | 생성된 테이블에 대한 타입 진입점: `query`, `mutate`, `batch`, `queryAll`, `queryKeysetPages`, `where`가 선언된 이름/파라미터/컬럼만 받음 |
| `json-adapter-gen-types <manifest> [<out.d.ts>]` | 위의 Node 명령. 출력 경로가 없으면 stdout에 씀 |

생성된 타입이 없으면 모든 동작과 타입은 오늘과 똑같습니다. 타입 클라이언트는
같은 호출들에 대한 컴파일타임 관점일 뿐이며 런타임 동작은 바꾸지 않습니다.

## 2.x에서 옮기기

2.x API는 deprecated 되었지만 계속 지원됩니다. backend는 이제 기본으로 v3를 서빙하므로
2.x API는 모든 요청에 `X-JA-Version: 2`를 보내 v2 동작을 유지합니다. 클라이언트 호출과
어댑터별 서버 설정은 [docs/migration-2-to-3.md](docs/migration-2-to-3.md)를 참고하세요.

**클라이언트 번들과 서버 파일은 함께 올리세요.** 서버 어댑터만 교체하고 헤더를 보내지 않는
예전 2.x 클라이언트 번들을 그대로 두면, 이제 v3 응답을 받게 되어 페이지가 깨집니다.

| 2.x | 3.0 |
| --- | --- |
| `db.get({ host, name, param })` | `db.query(name, params)` |
| `db.post` / `db.put` / `db.delete` | 서버에 선언한 write 쿼리와 함께 `db.mutate(name, params)` |
| `db.filter(col, sign, value)` 후 `db.get(...)` | `db.query(name, params, { filter: [...] })` (또는 `db.where(col, op, value)`) |
| `db.promise.start()` / `db.promise.end()` | `Promise.all([...])` |
| `db.file.upload({ target, folder }, cb)` | `db.upload(fileInput, { folder })` |
| `db.debug(true)` | `db.configure({ logLevel: 'debug' })` (또는 `db.setLogLevel`) |

3.0 API에는 전역 filter 큐가 없습니다: filter는 호출마다 전달합니다. 엔드포인트는
런타임에 설정할 수 있고(`db.configure({ endpoint })`), 에러는 jQuery-style
deferred 대신 reject됩니다.

`db.batch(steps)`는 1~50개의 쓰기 단계를 하나의 데이터베이스 트랜잭션으로
실행합니다: 모든 단계는 같은 연결의 쓰기 쿼리여야 하고, auth hook은 실행 전에
단계마다 실행되며, 중간 실패는 전부 롤백합니다 — rejection의 `step` 필드가
실패한 단계를 알려줍니다. 단계에는 `expect: { affected: n }`을 선언할 수 있고
(다르면 배치 전체가 `409 batch_failed`로 롤백), 파라미터 값으로 이전 단계의
insert id에 바인딩되는 `{ $insertId: k }`를 쓸 수 있습니다(배치 안에서만 허용되는
유일한 객체 값). 암시적으로 커밋되는 문장(예: MySQL DDL)은 롤백할 수 없으므로
원자성이 필요하면 배치에 넣지 마세요. 자세한 내용은
[docs/backend-contract.md](docs/backend-contract.md)의 B.2.3을 참고하세요.

## 바로 쓰기

``` js
db.configure({ endpoint: '/common/adapter/json_adapter.php' });

try {
  const rows = await db.query('getUser', { id: 1 });
  console.log(rows);
} catch (error) {
  // error.status, error.code, error.title, error.detail
  console.log(error.code, error.title);
}
```

## 요청이 향하는 경로

어댑터 엔드포인트는 클라이언트가 로드될 때 한 번 정해집니다.

* 어댑터: `<JsonAdapter 스크립트가 서빙된 디렉터리>/json_adapter.php`
* 업로드: `<JsonAdapter 스크립트가 서빙된 디렉터리>/upload.php`

빌드한 파일을 어댑터와 같은 디렉터리에서 서빙해야 한다는 뜻입니다.
`/common/adapter/json-adapter.js`는 `/common/adapter/json_adapter.php`를
호출합니다. `<script>` 요소를 찾지 못하는 경우(로드 후 실행되는 번들 등)에는
`/common/adapter`가 기본값으로 쓰입니다.

이 경로를 런타임에 지정하는 옵션은 없습니다. 다른 엔드포인트를 쓰려면 모든 요청
메소드의 두번째 인자로 url을 넘기세요.

``` js
db.get({ any: 'payload' }, 'https://api.example.com/users');
```

custom url을 사용하면 payload는 작성한 그대로 전송됩니다 — `ja_*`로 감싸지
않고, [filter](#dbfilter) 큐도 건드리지 않습니다.

3.0 API는 `db.configure({ endpoint, uploadEndpoint })`로 엔드포인트를 런타임에
바꿀 수도 있습니다. `uploadEndpoint`를 지정하지 않으면 query 엔드포인트의 확장자를
유지한 채 유도합니다: `json_adapter.php` -> `upload.php`, `json_adapter.jsp` ->
`upload.jsp`, `json_adapter.asp` -> `upload.asp`, .NET 라우트인 `/json_adapter` ->
`/upload`.

## API

모든 요청 메소드는 [deferred](#deferred-객체)를 반환합니다.

### db.get

SELECT 쿼리만 실행 가능합니다.

``` js
db.get({
  name: 'getUser',
  param: [1, 2],
  paging: true,
})
  .then(function (data, status, response) {
    console.log(data);
  });
```

| 옵션 | 전송 키 | 비고 |
| --- | --- | --- |
| `host` | `ja_host` | backend host id (멀티 DB) |
| `name` | `ja_name` | 어댑터에 선언한 쿼리명 |
| `param` | `ja_param[]` | positional 파라미터 |
| `paging` | `ja_paging` | 지정했을 때만 전송: `true`면 1페이지 + 어댑터 기본 size, `{ page: 2, size: 20 }`으로 페이지와 크기를 직접 지정 |
| `decode` | `ja_decode` | boolean일 때만 전송 |
| `type: 'custom'` | `ja_type=getDBCust` | `getDBFunc` 대신 custom 쿼리 분기 사용 |

큐에 담긴 [filter](#dbfilter)는 `ja_filter[…]`로 첨부되고 큐는 비워집니다.

### db.post

INSERT 쿼리만 실행 가능합니다. payload는 JSON body로 전송됩니다.

``` js
db.post({
  name: 'insertUser',
  param: [{ id: 1, name: 'eunkwang' }],
})
  .then(function (data, status, response) {
    console.log(data);
  });
```

`host`, `name`, `param`만 `ja_host`, `ja_name`, `ja_param`으로 나갑니다.
`paging`, `decode`, 큐에 담긴 filter는 첨부되지 않고 filter 큐는 다음
`get`/`put`/`delete`까지 유지됩니다.

### db.put

UPDATE 쿼리만 실행 가능합니다.

``` js
db.filter('code', 'eq', 7);

db.put({
  name: 'updateUser',
  param: ['eunkwang'],
})
  .then(function (data, status, response) {
    console.log(data);
  });
```

큐에 담긴 filter는 `ja_filter`로 첨부되고 비워집니다.

### db.delete

DELETE 쿼리만 실행 가능합니다. payload와 filter 동작은 `db.put`과 같습니다.

``` js
db.filter('code', 'in', [1, 2]);

db.delete({
  name: 'deleteUser',
  param: [],
})
  .then(function (data, status, response) {
    console.log(data);
  });
```

### db.filter

다음 `get`, `put`, `delete`에 쓸 조건을 큐에 쌓습니다. 중첩으로 사용이 가능합니다.

``` js
db.filter('created_at', 'lt', Date.now(), 'DATE');
db.filter('code', 'eq', code);
db.filter('content', 'like', content);

db.get({ name: 'search', param: [] });
// 쿼리 실행 시 filter 큐는 초기화됩니다
```

``` js
db.filter(column, sign, value, format);
```

| 인자 | 의미 |
| --- | --- |
| `column` | 컬럼명 |
| `sign` | 비교 타입 (`eq`, `lt`, `gt`, `like`, `in`, `notin`, `btw` 등) |
| `value` | 비교값; `btw`, `between`, `in`, `i`, `notin`, `ni`는 array |
| `format` | 어댑터에 전달하는 포매팅 힌트 (예: `DATE`) |

클라이언트가 검사하는 것은 array를 요구하는 sign뿐입니다: `btw`, `between`, `in`,
`i`, `notin`, `ni`는 array가 아니면 거부합니다. 그 외의 sign은 백엔드 어댑터가
해석합니다. `db.filter`는 인자가 잘못됐으면 `false`를 반환하고, `column`이나
`sign`이 없으면 그냥 무시됩니다.

### db.promise

비동기 쿼리 결과를 하나의 콜백으로 순차적으로 반환합니다. jQuery의 `$.when`과
같이 settles합니다.

``` js
db.promise.start();

db.get({ name: 'getUser', param: [1] });
db.get({ name: 'getPosts', param: [1] });
db.get({ name: 'getTags', param: [1] });

db.promise.end()
  .then(function () {
    // arguments에는 요청 수만큼 (data, status, response) triple이 들어옵니다
    if (db.promise.result(arguments)) {
      // 모든 트랜잭션이 성공했고 `code`가 truthy라는 뜻입니다
    }

    // parsing을 주면 같은 arguments에서 데이터 셋을 뽑습니다
    const rows = db.promise.result(arguments, true);
  })
  .fail(function (response, status, cause) {
    // 첫 실패가 session 전체를 reject합니다
    dbLog('promise failed: ' + status);
  });
```

| 메소드 | 용도 |
| --- | --- |
| `db.promise.start()` | 요청 수집 시작, session 초기화 |
| `db.promise.end()` | session 종료, 합쳐진 deferred 반환 |
| `db.promise.result(args)` | 모든 response에 `code`가 있으면 `true`, 아니면 `false` |
| `db.promise.result(args, true)` | parsing한 response 배열 |
| `db.promise.set(array)` | 직접 만든 요청으로 수집 배열을 대체 |

요청이 하나인 session은 unwrapped 상태로 남습니다: `then`이
`(data, status, response)`를 바로 받고, `result(arguments)`도 그대로 동작합니다.

`db.promise.set`은 직접 만든 요청을 넘길 때 씁니다. plain promise도 허용되며
단일 값 결과로 취급됩니다.

### db.file.upload

file input에서 첫번째로 선택된 파일을 multipart form data로 업로드합니다.
`target`은 input 요소의 **id**입니다.

``` js
db.file.upload({
  type: 'image',                              // image | video | document | excel
  target: 'avatar',                           // file input의 id
  folder: '/upload/doc/',                     // 필수: 업로드 대상 폴더
  size: 30,                                   // 최대 사이즈(MB)
  pixel: [300, 400],                          // 최대 [width, height]
}, function (result) {
  if (result.code) {
    // result.data로 업로드 된 파일 정보를 받을 수 있습니다
  } else {
    // 어댑터가 파일을 거부했습니다
  }
});
```

`folder`와 `target` 둘 다 필수입니다. 하나라도 없거나 id를 찾지 못하면
`upload parameter error`만 로그되고 콜백은 등록되지 않습니다. 콜백은 업로드
엔드포인트가 돌려준 parsed JSON으로 실행됩니다. 실패는 콜백이 아니라 `db.log`로
남습니다.

form 필드는 `file`, `folder`, `type`, `size`, `width`, `height`입니다. `FormData`를
쓸 수 없는 환경에서는 숨김 form을 iframe에 submit하고 그 응답을 읽어옵니다.

`db.file.delete`는 존재하지만 아직 동작하지 않습니다.

### db.fill

key와 `name`이 일치하는 form 컨트롤에 데이터를 넣어줍니다.
`INPUT, SELECT, CHECKBOX, RADIO, TEXTAREA` 값은 text로 기록되며 HTML로 해석되지 않습니다.

``` js
db.fill({
  title: 'hello',
  city: 'busan',
  bio: 'line',
});
```

* `input[type=radio]`, `input[type=checkbox]`: `value`가 일치하는 것만 checked되고 나머지는 그대로 둡니다.
* 그 외 `input`, `select`, `textarea`: name을 공유하는 모든 요소의 `.value`를 설정합니다.
* 그 외 요소(`div[name=…]` 등): text content를 설정합니다.

``` js
db.fill(data, {
  // hook은 textarea와 form 이외의 요소에만 적용됩니다
  summary: function (value) {
    return Number(value) === 1 ? '11' : '22';
  },
});

// 세번째 인자: hook만 호출하고 값은 기록하지 않습니다
db.fill(data, hooks, true);
```

`input`, `select`에서는 hook이 호출되지 않습니다. 매칭되는 이름이 없으면 그 key는
넘어갑니다.

### db.format.innerJoin

두 쿼리 결과를 해당 컬럼 기준으로 합칩니다. 처음 등장한 순서를 유지합니다.

``` js
const rows = Array.from(db.format.innerJoin(data, data2, 'id'));

// [{ id: 1, name: 'a', age: 30 }, { id: 2, name: 'b' }, { id: 3, age: 40 }]
```

``` js
db.format.innerJoin(left, right, by, select, omit);
```

| 인자 | 의미 |
| --- | --- |
| `left`, `right` | 합칠 두 row 배열 |
| `by` | join 컬럼; `by` 값이 `undefined`이거나 `null`인 row는 버립니다 |
| `select` | 남길 컬럼 목록 (선택) |
| `omit` | 지정하면 `select`가 남길 컬럼 대신 지울 컬럼 목록이 됩니다 |

같은 컬럼이 충돌하면 right쪽 값이 left를 덮습니다. 이름과 달리 merge는 한쪽에만
있는 row도 유지합니다 — key로 join할 뿐, 양쪽 일치를 요구하지 않습니다.

반환값은 internal string key를 함께 들고 있는 array입니다. plain row 배열처럼
쓰려면 `Array.from`(또는 spread)을 거치세요.

### db.setLogLevel / db.getLogLevel

``` js
db.setLogLevel('debug'); // 'debug' | 'info' | 'warn' | 'error' | 'silent'
db.getLogLevel();        // -> 'debug'
```

로그 레벨은 내부 메시지 출력 여부를 제어합니다.

| 레벨 | 포함 내용 |
| --- | --- |
| `debug` | 요청/응답 추적(요청 메서드와 payload)과 수동 `db.log()` 메시지 |
| `info` | 일반 라이프사이클 메시지(예: promise 배열 설정) |
| `warn` | 복구 가능한 문제(잘못된 파라미터 / 잘못된 로그 레벨) |
| `error` | 실패(요청/파싱/업로드/promise 오류) |
| `silent` | 로그 없음 |

기본 레벨은 `silent`이며, debug mode를 켜기 전에는 아무것도 로그되지 않던 기존 동작을 그대로 유지합니다. `setLogLevel()`에 잘못된 값을 전달하면 무시하고 현재 레벨을 유지합니다(현재 레벨이 warn을 허용하는 경우에만 경고를 한 번 출력합니다).

### db.debug / db.log

``` js
db.debug(true);     // 1, 0도 허용; 그 외 값은 무시됩니다
db.log('hello');    // debug mode가 켜져 있을 때만 timestamp와 함께 출력
```

`db.debug()`는 deprecated 되었으며 `db.setLogLevel()` 사용을 권장합니다. `db.debug(true)`는 `debug` 레벨로 매핑되고, `db.debug(false)`는 기본 레벨로 되돌립니다. 호환성을 위해 런타임 deprecation 경고는 출력하지 않습니다. 요청과 payload는 `debug` 레벨에서 자동으로 로그됩니다.
## deferred 객체

요청은 jQuery-style deferred를 반환합니다. jQuery deferred가 아닙니다.

``` js
const request = db.get({ name: 'getUser', param: [] });

request.state();          // 'pending' | 'resolved' | 'rejected'

request
  .done(function (data, status, response) {})
  .fail(function (response, status, cause) {})
  .always(function () {});

request
  .then(function (data, status, response) { return data; }, function (response, status, cause) {})
  .catch(function (response, status, cause) {})
  .finally(function () {});
```

| 핸들러 | 인자 |
| --- | --- |
| `done`, `then`의 첫번째 인자 | `(data, 'success', response)` |
| `fail`, `then`의 두번째 인자, `catch` | `(response, status, cause)` |
| `always` | fired된 outcome과 같은 triple |

실패 status는 jQuery ajax stack이 주던 값을 그대로 씁니다.

| 원인 | `response` | `status` | `cause` |
| --- | --- | --- | --- |
| HTTP error (non-2xx) | `Response` | `error` | `null` |
| body가 유효한 JSON이 아님 | `Response` | `parsererror` | `null` |
| `fetch` 자체가 reject | `null` | `error` | `Error` (예: `TypeError: Failed to fetch`) |

`then`, `catch`, `finally`는 새 deferred를 반환하고, `done`, `fail`, `always`는
jQuery처럼 원래 deferred를 반환합니다. `then`은 jQuery 3의 promise semantics가
아니라 이 wrapper의 argument-spread 규칙을 따릅니다. `fail`/`catch` 핸들러가 없는
rejection은 jQuery처럼 조용히 무시됩니다.

`response`는 fetch [`Response`](https://developer.mozilla.org/en-US/docs/Web/API/Response)입니다:
`response.ok`, `response.status`, `response.headers`. `responseText`는 없습니다.

## 요청 규격

백엔드 어댑터 규격은 1.x와 동일합니다.

`GET`은 payload를 jQuery `$.param`과 같은 방식으로 query string으로 보냅니다:

``` text
ja_host=main
ja_type=getDBFunc           # type: 'custom'이면 getDBCust
ja_name=getUser
ja_param[]=1
ja_param[]=2
ja_paging=true              # 지정했을 때만, 객체 형태는 ja_paging[page]=2&ja_paging[size]=20으로 전송
ja_decode=true              # boolean일 때만
ja_filter[0][column]=age
ja_filter[0][sign]=gt
ja_filter[0][value]=10
ja_filter[0][format]=
```

`POST`, `PUT`, `DELETE`는 같은 payload를 JSON body로 보냅니다:

``` json
{
  "ja_host": "main",
  "ja_type": "setDBFunc",
  "ja_name": "updateUser",
  "ja_param": ["eunkwang"],
  "ja_filter": [
    { "column": "code", "sign": "eq", "value": 7, "format": "" }
  ]
}
```

모든 요청에 다음 header가 붙습니다:

| Header | 값 |
| --- | --- |
| `content-type` | `application/json; charset=UTF-8` |
| `x-ja-version` | `2` (2.x API가 legacy protocol을 명시적으로 선택; 서버 기본값은 v3) |
| `x-ja-callfrom` | 요청한 페이지의 url |
| `x-ja-calltime` | unix time (초) |
| `cache-control` | `no-cache` |

어댑터는 JSON으로 응답해야 하고, `db.promise.result`는 truthy한 `code`를 성공으로
취급합니다. 예: `{ "code": 1, "data": [] }`.

## 백엔드 어댑터

현재까지 지원하는 언어와 1.x부터 이어진 지원 수준:

| Backend | 비고 |
| --- | --- |
| PHP (완벽한 호환) | 쿼리, filter, custom 쿼리, promise session, upload |
| .NET (`src/adapters/cs/`) | 전체 지원: 쿼리, filter, custom 쿼리, promise session, upload |
| Classic ASP | 쿼리 호출과 filter; 원 문서에 promise 기능 없음 |
| JSP (`src/adapters/jsp/`) | Jakarta Servlet 6 / Java 21 어댑터: 쿼리, filter, 페이징, 쓰기, upload ([src/adapters/jsp/README.md](src/adapters/jsp/README.md) 참고) |

PHP와 .NET 어댑터는 이 저장소에 포함되어 있습니다. 요청 규격과 모든 어댑터가 따르는
보안 규칙은 [docs/backend-contract.md](docs/backend-contract.md)에서, PHP 어댑터
설치는 [src/adapters/php/README.md](src/adapters/php/README.md)에서, .NET 어댑터 설치는
[src/adapters/cs/README.md](src/adapters/cs/README.md)에서 확인하세요. 같은 API는
[docs/openapi.yaml](docs/openapi.yaml)에 OpenAPI 3.1 문서로 정리되어 있고,
.NET(`src/adapters/cs/`), JSP, Classic ASP 어댑터를 포함한 모든 어댑터는 이 문서를 따라야
합니다. 이 저장소가 버전 관리하는 것은 클라이언트, 요청 규격, PHP 어댑터,
.NET 어댑터입니다.

## 브라우저 지원

`fetch`와 native `Promise`를 갖춘 브라우저: 현재 Chrome, Edge, Firefox, Safari와
그 webview. Internet Explorer 11은 지원하지 않습니다 — 아래 설명된 legacy 빌드를
쓰세요.

패키지는 브라우저에서 동작합니다. 이 저장소를 작업할 때만 Node.js 26(mise로
설치)이 필요합니다([개발](#개발)).

## 저장소의 파일

| 경로 | 내용 |
| --- | --- |
| `src/` | JsonAdapter 2.0 TypeScript 소스 모듈(`index.ts`가 public API를 re-export) |
| `dist/json-adapter.mjs` | ESM 빌드, `npm run build`가 생성 |
| `dist/json-adapter.js` | IIFE 빌드(전역 `db`), `npm run build`가 생성 |
| `dist/types/index.d.ts` | public API에 대한 TypeScript declarations (IIFE 빌드가 만드는 전역 `db` 포함) |
| `json_adapter.js` | **legacy JsonAdapter 1.2**, jQuery 기반 빌드. jQuery를 유지해야 하는 페이지용으로 남겨 뒀습니다 (1.x 이후 lint 수준 편집만 적용) |
| `test/` | vitest 스위트 (`npm test`) |
| `src/adapters/php/` | PHP backend adapter (`json_adapter.php`, `upload.php`, 테스트) |
| `src/adapters/asp/` | IIS용 Classic ASP (VBScript) 백엔드 어댑터 (**미검증**: 이 저장소에는 Classic ASP 자동 CI/런타임 테스트가 없으므로 `src/adapters/asp/README.md` 참고) |
| `src/adapters/jsp/` | Jakarta Servlet 6 / Java 21 어댑터 (`JsonAdapterServlet`, `UploadServlet`, 테스트) |
| `src/adapters/cs/` | .NET backend adapter (`JsonAdapter` 프로젝트, xUnit 테스트) |
| `examples/quickstart-php/` | 실행 가능한 PHP + SQLite 빠른 시작 (두 명령, 데이터베이스 서버 불필요) |
| `site/` | 데모 사이트 소스 (GitHub Pages; 시뮬레이션 백엔드, 패키지에는 포함되지 않음) |
| `docs/backend-contract.md` | 어댑터가 구현하는 요청 규격과 보안 규칙 |
| `docs/openapi.yaml` | 백엔드 어댑터 API의 OpenAPI 3.1 문서, 모든 어댑터가 공유 |
| `CHANGELOG.md` | 릴리스 노트 |

npm 패키지에는 `dist/`, legacy `json_adapter.js`, `README.md`,
`README.ko.md`, `CHANGELOG.md`가 포함됩니다.

## jQuery 버전에서 옮기기

1. JsonAdapter가 요구했던 jQuery script 태그와, JsonAdapter 때문에 올려둔 jQuery를
   제거합니다. 2.0 빌드를 로드하세요.

   ``` html
   <!-- before -->
   <script src="/common/adapter/jquery.js"></script>
   <script src="/common/adapter/json_adapter.js"></script>

   <!-- after -->
   <script src="/common/adapter/json-adapter.js"></script>
   ```

   `json_adapter.js`(1.2)는 jQuery를 아직 제거할 수 없는 페이지를 위해 여전히
   저장소에 있습니다. 이 저장소에 있는 유일한 jQuery 기반 파일이고, npm entry
   point가 서빙하는 파일이 아닙니다.

2. 호출부는 그대로 둡니다: `db.get/post/put/delete`, `db.filter`, `db.fill`,
   `db.format.innerJoin`, `db.promise.start/end/result/set`, `db.file.upload`,
   `db.debug`, `db.log`과 인자 구성은 변하지 않았습니다.

3. 핸들러 인자의 모양은 같지만, 성공 핸들러의 세번째 인자가 jqXHR 대신 fetch
   `Response`입니다. `jqXHR.status`, `jqXHR.responseText` 대신 `response.ok`,
   `response.status`, `response.headers`를 쓰세요.

4. HTTP 실패는 jQuery transport에서 나오지 않습니다. `fail`이
   `(response, 'error'|'parsererror', cause)`를 받고, network 실패는
   `(null, 'error', TypeError: Failed to fetch)`입니다.

5. jQuery 전용 기능은 사라졌습니다: `$.ajaxSetup`, `$.ajax` prefilter, `xhrFields`,
   `dataType`, `beforeSend`, 그리고 jQuery deferred 확장(`.pipe`, `.progress`,
   `.resolve`, `.reject`, `$.when`, `$.Deferred`). 이런 것은 자체 `fetch` 호출로
   만들거나 legacy 파일을 유지하세요.

6. `x-ja-callfrom`, `x-ja-calltime` header 때문에 어댑터가 다른 origin에 있으면
   `Access-Control-Allow-Headers`에 허용되어 있어야 합니다. v3 요청의
   `X-JA-Version`도 마찬가지이며, 다른 origin으로 보내는 키가 있는 쓰기의
   `Idempotency-Key`도, 자신의 request id를 보낼 때의 `X-Request-Id`도
   마찬가지입니다. 브라우저 코드에서 응답의 `X-Request-Id`를 읽으려면 사이트가
   `Access-Control-Expose-Headers: X-Request-Id`로 노출해야 합니다.

7. IE11은 지원하지 않습니다.

## 개발

개발은 [mise](https://mise.jdx.dev/)를 통해 Node.js 26에서 이루어집니다. 도구와
git hook은 한 번만 설치하면 됩니다:

``` bash
mise install
mise run hooks
```

이후에는 평소처럼:

``` bash
npm ci
npm run lint
npx tsc --noEmit
npm test
npm run build
```

소스는 TypeScript(`tsc --noEmit`, TypeScript 7)로 작성하고 tsup으로 번들합니다(ESM `dist/json-adapter.mjs`, CommonJS `dist/json-adapter.cjs`, 전역 `db` IIFE `dist/json-adapter.js`). 선언 파일은 `tsc`가 `dist/types/`로 생성합니다.

`npm run lint`와 `npm run format`은 Biome(`biome check`)이고, 같은 검사가 hk
(`hk.pkl`)를 통해 pre-commit에서도 돕니다. 배포되는 패키지는 `engines.node`를
`>=18`로 선언하고 `fetch`만 있으면 동작합니다 — Node 26은 이 저장소를
개발·테스트하는 버전이지 라이브러리의 요구사항이 아닙니다. CI
(`.github/workflows/ci.yml`)는 hk 검사, 타입 검사, test suite, build를 Node 26에서
실행합니다.

# TODO

* CSRF 공격에 대한 보안 => content-type json으로 처리

## JS

* Long polling
* `db.helper.dangerousHtml('element id,class', html)`처럼 html을 입력하는 함수를 분리하고, 나머지는 text만 기록하는 helper로 정리하는 작업 (이 작업으로 서버에서 xss replacer 부분을 제거할 수 있을 듯)
* pagination을 서버에선 `laravel`처럼 반환해주고 JS 단에서 처리가 가능하게 변경하기

``` json
{
  "total": 50,
  "per_page": 15,
  "current_page": 1,
  "last_page": 4,
  "from": 1,
  "to": 15,
  "data": [
    {
      // Result Object
    },
    {
      // Result Object
    }
  ]
}
```

## PHP

* mysql, mysqli, pdo 연결 모두 지원
* Classify

## ASP

* 기본 기능 추가
* 파일업로드 컴포넌트를 무료버전의 좋은 걸 찾아야한다
* Classify

## License

Apache-2.0
