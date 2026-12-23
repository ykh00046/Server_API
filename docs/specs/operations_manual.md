# Production Data Hub - 운영 매뉴얼

> 대상: 시스템 운영자
> 기준 버전: v8 (2026-02-26)
> 프로젝트 경로: 프로젝트 루트 기준 (`Server_API`, 현재 워크스페이스 예: `/mnt/c/X/Server_API`)

---

## 목차

1. [서비스 구성](#1-서비스-구성)
2. [서버 시작 / 중지](#2-서버-시작--중지)
3. [상태 확인](#3-상태-확인)
4. [로그 관리](#4-로그-관리)
5. [DB 백업 / 복구](#5-db-백업--복구)
6. [DB Watcher 운영](#6-db-watcher-운영)
7. [장애 대응](#7-장애-대응)
8. [연말 Archive 전환 절차](#8-연말-archive-전환-절차)
9. [설정 변경](#9-설정-변경)
10. [정기 점검 체크리스트](#10-정기-점검-체크리스트)
11. [자재 백업 운영 (materials-api-v1)](#11-자재-백업-운영-materials-api-v1)

---

## 1. 서비스 구성

```
[Manager GUI]  →  API Server (port 8000)
               →  Portal 봇  (webcloring-pdf)
               →  DB Watcher (백그라운드)

[DB 파일]
  database/production_analysis.db   Live DB  (당해 연도)
  database/archive_2025.db          Archive  (2025 이하)
  database/backups/                 자동 백업 디렉토리

[로그]
  logs/app.log       API 로그  (최대 10MB × 5개)
  logs/watcher.log   Watcher 로그
```

### 포트 정보

| 서비스 | 기본 포트 | 환경변수 |
|--------|---------|---------|
| API Server | 8000 | `API_PORT` |

> 화면은 Dashboard-Raw_material(8503)이 서빙한다. Server_API 자체 Streamlit 대시보드(8502)는 2026-10 폐지됨.

---

## 2. 서버 시작 / 중지

### 방법 1: Manager GUI (deploy-ops 미설치 PC)

> 운영 PC는 `deploy-ops`의 작업 스케줄러로 돈다(`deploy-ops/README.md`). 그 모드에서 매니저는 관찰만 한다.

```bash
# 프로젝트 루트에서
python manager.py
```

- GUI에서 API / Portal / Watcher 버튼으로 개별 제어
- 시스템 트레이에서 최소화 후 백그라운드 운영 가능

### 방법 2: 개별 터미널 실행

```bash
# 가상환경 활성화
.\.venv\Scripts\activate

# API 서버
python -m uvicorn api.main:app --host 0.0.0.0 --port 8000

# DB Watcher 데몬 (별도 터미널)
python tools/watcher.py --daemon --interval 3600
```

### Windows 부팅 시 자동 시작 (선택)

작업 스케줄러에 등록하면 재부팅 후에도 서비스가 자동으로 시작됩니다.

```
작업 스케줄러 → 기본 작업 만들기
  트리거: 컴퓨터 시작 시
  동작: 프로그램 시작
    프로그램: [프로젝트 루트]\.venv\Scripts\python.exe
    인수:     manager.py
    시작 위치: [프로젝트 루트]
```

### Manager 종료 동작 (manager-orphan-prevention-v1, 2026-04-24)

**정상 종료 경로**:
- **Tray → "완전 종료"**: `shared.process_utils.kill_process_tree`로 API / Portal 자식 프로세스 트리 전체 정리
  - psutil로 descendants를 **사전 스냅샷** → graceful `terminate()` → `wait_procs` → 강제 `kill()` → 최후 `taskkill /F /T` fallback
- **콘솔 `Ctrl+C`** (직접 `python manager.py` 실행 시): `signal.SIGINT` 핸들러가 main Tk thread에 `_cleanup_and_exit` schedule
- **창 X 버튼**: tray로 숨김 (원 디자인). tray 초기화 실패 시 `messagebox.askyesno`로 종료 확인 dialog fallback

**종료 확인 방법**:
```bash
# 종료 후 5초 뒤 포트가 free 인지 검증
netstat -ano | findstr ":8000"
```

**강제 종료 (작업 관리자) 시 주의**:
manager를 작업 관리자로 강제 종료하면 `atexit` 훅이 실행되지 않아 자식 프로세스가 남을 수 있습니다.
다음 실행 전에 잔존 프로세스를 정리하세요:
```bash
# PID 확인
Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -match 'uvicorn' } | Select-Object ProcessId, CommandLine

# 개별 종료
taskkill /F /T /PID <PID>
```

이 edge case는 후속 사이클 `manager-pid-recovery-v2`(조건부)에서 startup PID 정리로 커버 검토 중입니다.

---

## 3. 상태 확인

### 빠른 헬스체크

```bash
# 서버 상태 (DB 연결, 캐시 현황, 디스크)
curl http://localhost:8000/healthz
```

**정상 응답 예시**
```json
{
  "status": "ok",
  "database": "connected",
  "db_size_mb": 4.07,
  "archive_db": "available",
  "cache": { "size": 12, "maxsize": 200 },
  "disk_free_gb": 45.2
}
```

**주의 상황**
| `status` 값 | 의미 | 대응 |
|------------|------|------|
| `ok` | 정상 | — |
| `degraded` | DB 연결 불안정 | [7.1 DB 연결 오류](#71-db-연결-오류) 참고 |
| `disk_free_gb` < 5 | 디스크 부족 | 오래된 백업/로그 정리 |

---

## 4. 로그 관리

### 로그 파일 위치

| 파일 | 내용 | 보관 정책 |
|------|------|----------|
| `logs/app.log` | API 요청, Slow Query | 10MB × 5개 롤링 |
| `logs/watcher.log` | DB 변경 감지, 인덱스 복구, ANALYZE | 무제한 (수동 관리) |

### 유용한 로그 패턴

```bash
# 최근 에러 확인
grep "ERROR\|WARN" logs/app.log | tail -50

# Slow Query 확인 (500ms 초과)
grep "SLOW QUERY" logs/app.log

# 특정 제품 쿼리 추적
grep "BW0021" logs/app.log | tail -30

# ANALYZE 실행 이력
grep "ANALYZE" logs/watcher.log

# 인덱스 복구 이력
grep "Healed\|Creating missing" logs/watcher.log
```

### watcher.log 정기 정리 (수동)

```bash
# 30일 이상 된 로그 백업 후 초기화
copy logs\watcher.log logs\watcher.log.bak
echo. > logs\watcher.log
```

---

## 5. DB 백업 / 복구

### 자동 백업 정책

| DB | 보관 개수 | 파일명 패턴 |
|----|----------|-----------|
| Live (`production_analysis.db`) | 최근 30개 | `production_YYYYMMDD_HHMMSS.db` |
| Archive (`archive_2025.db`) | 최근 12개 | `archive_2025_YYYYMMDD_HHMMSS.db` |

보관 개수는 날짜가 아니라 파일 개수다. 인자 없는 실행은 Archive도 매번 백업하므로, 아래처럼 매일 실행하면 Live는 30일치, Archive는 12일치가 남는다.

백업 디렉토리: `database/backups/`

### 수동 백업 실행

```bash
# Live + Archive 전체 백업
python tools/backup_db.py

# Live만
python tools/backup_db.py --live

# Archive만
python tools/backup_db.py --archive

# 오래된 백업 정리만 (백업 없음)
python tools/backup_db.py --cleanup
```

### 백업 스케줄링 (Windows 작업 스케줄러)

운영 PC에서는 `ProductionHubBackup` 작업이 매일 03:00에 자동으로 백업한다(자재·알림·이상탐지 DB 포함, 각 최근 30개).
자동 배포가 작업을 등록하므로 따로 만들 것은 없다. 기록은 `deploy-ops\logs\backup.log`에 남는다.

### DB 복구 절차

```bash
# 1. 서비스 중지 (Manager GUI에서)

# 2. 현재 DB 임시 보관
copy database\production_analysis.db database\production_analysis.db.broken

# 3. 복구할 백업 파일 확인
dir database\backups\production_*.db

# 4. 백업으로 복구
copy database\backups\production_20260225_020000.db database\production_analysis.db

# 5. DB 무결성 확인
python -c "
import sqlite3
conn = sqlite3.connect('database/production_analysis.db')
result = conn.execute('PRAGMA integrity_check').fetchone()
print('무결성:', result[0])
conn.close()
"

# 6. 서비스 재시작
```

---

## 6. DB Watcher 운영

Watcher는 DB 파일 변경을 감지하여 인덱스를 자동 복구하고,
24시간마다 `ANALYZE`를 실행하여 쿼리 플래너 통계를 갱신합니다.

### 상태 파일

```
database/.watcher_state.json
```

```json
{
  "live_mtime": 1740512400.0,
  "live_size": 4268032,
  "archive_mtime": 1740512000.0,
  "archive_size": 9424896,
  "last_analyze_ts": 1740512400.0
}
```

### 수동 실행 (단발)

```bash
# DB 상태 점검 + 인덱스 복구 + ANALYZE (필요 시)
python tools/watcher.py
```

### ANALYZE 강제 실행

`last_analyze_ts`를 0으로 초기화하면 다음 실행 시 강제로 ANALYZE됩니다.

```bash
python -c "
import json
with open('database/.watcher_state.json', 'r') as f:
    state = json.load(f)
state['last_analyze_ts'] = 0
with open('database/.watcher_state.json', 'w') as f:
    json.dump(state, f)
print('ANALYZE will run on next watcher cycle')
"
```

### 인덱스 수동 확인

```bash
python -c "
import sqlite3
conn = sqlite3.connect('database/production_analysis.db')
rows = conn.execute(\"PRAGMA index_list('production_records')\").fetchall()
for r in rows: print(r[1])
conn.close()
"
```

정상 출력:
```
idx_production_date
idx_item_code
idx_item_date
```

---

## 7. 장애 대응

### 7.1 DB 연결 오류

**증상**: `/healthz` 응답에 `"database": "error: ..."` 또는 API 500 오류

**체크리스트**
```bash
# 1. DB 파일 존재 확인
dir database\production_analysis.db

# 2. DB 잠금 확인 (ERP가 쓰는 중일 수 있음)
python -c "
import sqlite3
try:
    conn = sqlite3.connect('file:database/production_analysis.db?mode=ro', uri=True, timeout=3)
    conn.execute('SELECT 1')
    print('연결 OK')
    conn.close()
except Exception as e:
    print('연결 실패:', e)
"

# 3. WAL 파일 확인 (크기가 과도하면 체크포인트 필요)
dir database\production_analysis.db-wal
```

**WAL 체크포인트 강제 실행**
```bash
python -c "
import sqlite3
conn = sqlite3.connect('database/production_analysis.db')
conn.execute('PRAGMA wal_checkpoint(TRUNCATE)')
conn.close()
print('WAL checkpoint complete')
"
```

---

### 7.2 API 서버 응답 없음

**증상**: 브라우저/curl에서 연결 거부 또는 타임아웃

```bash
# 1. 프로세스 확인
tasklist | findstr python

# 2. 포트 점유 확인
netstat -ano | findstr :8000

# 3. 로그 끝부분 확인
type logs\app.log | more

# 4. 서버 재시작 (Manager GUI 또는 직접)
python -m uvicorn api.main:app --host 0.0.0.0 --port 8000
```

---

### 7.3 API 응답 느림

**증상**: 조회 응답(또는 Dashboard-Raw_material 화면 로딩)에 5초 이상 소요

**체크리스트**
1. `GET /healthz`에서 `cache.size` 확인 — 0이면 캐시 미적재 상태
2. 첫 로딩은 캐시 워밍업이 필요하므로 정상
3. 이후에도 느리면 쿼리 로그 확인:

```bash
grep "SLOW QUERY" logs/app.log | tail -20
```

**캐시 강제 초기화** (이상 데이터가 캐시된 경우)

캐시 강제 무효화 엔드포인트는 제공하지 않습니다 (익명 호출로 인한 캐시 박싱/RPS 증가 방지).
다음 두 가지 경로로 처리:

```bash
# 1) 자연 만료 대기 — 기본 TTL 5분 (shared/cache.py)
#    /metrics/cache 또는 /healthz 의 cache.size 가 줄어드는지 모니터링

curl http://localhost:8000/metrics/cache

# 2) 즉시 무효화가 필요하면 API 서버 재시작 (manager.py 또는 systemctl)
#    재시작 직후 /healthz cache.size = 0
```

> DB 변경(예: 새 import)으로 인한 캐시 무효화는 `db_version` 키로 자동 처리됩니다 — 수동 개입 불필요.

---

### 7.4 인덱스 누락

**증상**: 특정 쿼리가 비정상적으로 느림 (SLOW QUERY 로그 급증)

```bash
# Watcher 단발 실행으로 인덱스 자동 복구
python tools/watcher.py

# 복구 확인
grep "Healed\|Creating missing" logs/watcher.log | tail -10
```

---

### 7.5 디스크 공간 부족

**증상**: `/healthz`에서 `disk_free_gb` 5 미만

```bash
# 1. 현재 디스크 사용 확인
dir /s database\backups\ | findstr "파일"

# 2. 오래된 백업 정리 (정책 기준 초과분만 삭제)
python tools/backup_db.py --cleanup

# 3. 로그 정리
# logs/app.log.1 ~ app.log.5 는 롤링 파일, 필요 시 삭제 가능
del logs\app.log.5

# 4. WAL/SHM 파일 정리 (서비스 중지 후)
del database\production_analysis.db-wal
del database\production_analysis.db-shm
```

---

## 8. 연말 Archive 전환 절차

매년 12월 말 ~ 1월 초에 수행합니다.
**예시: 2026년 → 2027년 전환**

### 사전 확인 (12월 중)

```bash
# 현재 Live DB 레코드 수 확인
python -c "
import sqlite3
conn = sqlite3.connect('database/production_analysis.db')
count = conn.execute('SELECT COUNT(*) FROM production_records').fetchone()[0]
min_d = conn.execute('SELECT MIN(production_date) FROM production_records').fetchone()[0]
max_d = conn.execute('SELECT MAX(production_date) FROM production_records').fetchone()[0]
print(f'레코드: {count:,}건 | 기간: {min_d} ~ {max_d}')
conn.close()
"
```

### 전환 절차

#### Step 1. 서비스 중지
Manager GUI에서 API / Portal 중지

#### Step 2. 현재 DB 백업 (전환 전 최종 백업)

```bash
python tools/backup_db.py
```

#### Step 3. 신규 Archive DB 생성

```bash
# 기존 archive를 이전 연도로 이름 변경
rename database\archive_2025.db archive_2025_old.db

# 현재 Live DB를 새 Archive로 복사
python -c "
import sqlite3
src = sqlite3.connect('database/production_analysis.db')
dst = sqlite3.connect('database/archive_2026.db')
src.backup(dst)
src.close(); dst.close()
print('archive_2026.db 생성 완료')
"
```

#### Step 4. 신규 Live DB 생성

```bash
python -c "
import sqlite3
conn = sqlite3.connect('database/production_analysis.db')
conn.execute('''
    CREATE TABLE IF NOT EXISTS production_records (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        production_date TEXT NOT NULL,
        lot_number TEXT,
        item_code TEXT NOT NULL,
        item_name TEXT,
        good_quantity REAL DEFAULT 0
    )
''')
conn.commit()
conn.close()
print('신규 Live DB 생성 완료')
"
```

#### Step 5. `shared/config.py` 수정

```python
# 변경 전
ARCHIVE_CUTOFF_YEAR = 2026

# 변경 후
ARCHIVE_CUTOFF_YEAR = 2027
```

#### Step 6. `tools/backup_db.py` 파일명 수정

```python
# 변경 전
if run_backup(ARCHIVE_DB_FILE, "archive_2025", ARCHIVE_BACKUP_RETENTION):

# 변경 후
if run_backup(ARCHIVE_DB_FILE, "archive_2026", ARCHIVE_BACKUP_RETENTION):
```

#### Step 7. `ARCHIVE_DB_FILE` 경로 확인 및 수정

```python
# shared/config.py
# 변경 전
ARCHIVE_DB_FILE = DATABASE_DIR / "archive_2025.db"

# 변경 후
ARCHIVE_DB_FILE = DATABASE_DIR / "archive_2026.db"
```

#### Step 8. 인덱스 생성 및 검증

```bash
# Archive DB 인덱스 생성
python tools/watcher.py

# 무결성 확인
python -c "
import sqlite3
for db in ['database/production_analysis.db', 'database/archive_2026.db']:
    conn = sqlite3.connect(db)
    r = conn.execute('PRAGMA integrity_check').fetchone()[0]
    count = conn.execute('SELECT COUNT(*) FROM production_records').fetchone()[0]
    print(f'{db}: {r}, {count:,}건')
    conn.close()
"
```

#### Step 9. 서비스 재시작 및 검증

```bash
# 서비스 재시작 후
curl http://localhost:8000/healthz
curl "http://localhost:8000/summary/monthly_total?date_from=2026-01-01&date_to=2026-12-31"
curl "http://localhost:8000/summary/monthly_total?date_from=2027-01-01&date_to=2027-01-31"
```

#### Step 10. 기존 Archive 보관 또는 삭제

```bash
# 장기 보관이 필요한 경우 별도 저장소로 이동
# 필요 없으면 삭제
del database\archive_2025_old.db
```

### 전환 체크리스트

```
□ 전환 전 Live DB 백업 완료
□ archive_2026.db 생성 및 무결성 확인
□ 신규 Live DB 생성 완료
□ shared/config.py ARCHIVE_CUTOFF_YEAR = 2027 변경
□ shared/config.py ARCHIVE_DB_FILE 경로 변경
□ tools/backup_db.py 파일명 패턴 변경
□ 인덱스 3개 생성 확인 (watcher.py 실행)
□ /healthz 정상 확인
□ Archive 데이터 조회 정상 확인
□ Live 데이터 조회 정상 확인
```

---

## 9. 설정 변경

### 포트 변경

`.env` 파일 수정 후 서비스 재시작:

```env
API_PORT=8001
```

> **2026-10 폐지 잔존 키 정리:** 운용 PC `.env`에 남은 `GEMINI_API_KEY`, `DASHBOARD_PORT`, `DASHBOARD_API_KEY`,
> `CHAT_SESSION_*`는 더 이상 읽히지 않는 무해한 잔존이다. 다음 방문 때 해당 줄을 삭제하고 매니저를 재시작한다.

### Slow Query 임계값 변경

`shared/config.py`:
```python
SLOW_QUERY_THRESHOLD_MS = 500  # 기본 500ms, 낮출수록 더 많이 기록
```

### 캐시 TTL / 크기 변경

`shared/cache.py`:
```python
_api_cache = TTLCache(maxsize=200, ttl=300)  # TTL: 초 단위
```

### Rate Limit 변경

`shared/rate_limiter.py`의 전역 인스턴스(읽기 600/분 `read_rate_limiter`, 그 외 60/분 `api_rate_limiter`)를 바꾼다. `shared/config.py`의 `RATE_LIMIT_API` 상수는 이 인스턴스가 읽지 않는다.

### Watcher 실행 간격 변경

```bash
# 30분 간격으로 변경
python tools/watcher.py --daemon --interval 1800
```

---

## 10. 정기 점검 체크리스트

### 매일

```
□ /healthz 응답 확인 (status: ok)
□ disk_free_gb 5GB 이상 확인
□ logs/app.log 에러 없는지 확인
    grep "ERROR" logs/app.log | tail -20
```

### 매주

```
□ SLOW QUERY 로그 확인 및 분석
    grep "SLOW QUERY" logs/app.log
□ 백업 파일 생성 확인
    dir database\backups\ | tail -10
□ Watcher ANALYZE 실행 확인
    grep "ANALYZE OK" logs/watcher.log | tail -5
```

### 매월

```
□ database/backups/ 용량 확인
□ logs/ 용량 확인 및 정리
□ DB 무결성 검사
    python -c "
    import sqlite3
    for db in ['database/production_analysis.db', 'database/archive_2025.db']:
        conn = sqlite3.connect(db)
        print(db, conn.execute('PRAGMA integrity_check').fetchone()[0])
        conn.close()
    "
□ 인덱스 상태 확인 (python tools/watcher.py)
```

### 연 1회 (12월)

```
□ Archive 전환 계획 수립 (§8 참고)
□ ARCHIVE_CUTOFF_YEAR 변경 예정일 확정
□ 백업 정책 검토 (보관 개수 적정성)
□ 요구사항 변화 반영 여부 검토
```

---

## 10. 테스트 / 스모크 벽시계 (security-followup-observability)

**측정일**: 2026-04-24 (최근 사이클 반영)
**환경**: Windows 11, pytest 로컬 실행 (API TestClient in-process)

| 항목 | 값 |
|---|---|
| `pytest tests/ -q --ignore=tests/test_smoke_e2e.py` | **9.40s / 224 tests** (설계 목표 <30s ✅) |
| 증가분(2026-04-14 대비) | +91 tests (133 → 224) — security-hardening-v3, custom-query-bind-params-v1, tool-schema-smoke-test, manager-orphan-prevention-v1 기여 |
| 10k `/healthz` 스모크 | 수동 — `python scripts/perf_smoke.py --n 10000` 로 측정 |
| 10k 스모크 RSS Δ 목표 | < 50 MB |

### 수동 10k 스모크 실행 방법

```bash
# Terminal 1: API 기동
python manager.py  # or: uvicorn api.main:app --port 8000 --workers 1

# Terminal 2: 스모크 실행
python scripts/perf_smoke.py --url http://localhost:8000 --path /healthz --n 10000
# 출력 예: {"elapsed_sec": 7.42, "rps": 1347.7, "rss_delta_mb": 3.1, "counts": {"2xx": 10000}}
```

`psutil` 미설치 시 `rss_delta_mb` 는 null 로 출력되며 나머지는 정상 동작한다.

### 주의

- 이 스모크는 CI 에 편입되지 않는다 (과도한 시간 소모 및 서버 기동 의존).
- 회귀 관측에 사용할 때만 리눅스 운영 환경과 수치 비교.

---

## 11. 자재 백업 운영 (materials-api-v1)

INTEROJO 포털 자재요청을 webcloring-pdf 봇이 스크랩 → Excel → **Server_API
(`/materials/backup`)** 로 백업한다(구 Google Sheets 대체). 운용 PC는 GUI 없이
24시간 켜두므로, 모니터링·이력·수동 실행은 **Dashboard-Raw_material `/data-hub`**(8503)로 처리한다.

### 11.1 구성

```
[webcloring-pdf 봇]  --(자동화 종료 시 POST)-->  [API /materials/backup]  -->  materials.db
        │                                              │
   main.py --auto/--schedule                     [Dashboard-Raw_material /data-hub]  (목록/이력/Excel/수동 실행)
```

- 데이터 저장: `database/materials.db` (운영 DB와 분리). 문서번호(doc_number) 기준 upsert.
- 날짜 기준: **문서번호 앞 8자리(YYYYMMDD)** = `doc_date`. 정렬·필터가 이 값 기준(스크랩 시각 아님).

### 11.2 시작 / 중지 / 업데이트 (매니저)

루트 배치 스크립트로 운용한다. 매니저가 API·포털을 한 곳에서 관리.

| 스크립트 | 동작 |
|---|---|
| `manager.bat` | 매니저 실행(트레이, 콘솔 없음). API·포털 자식 관리 |
| `stop.bat` | API(8000) 포트 점유 프로세스 종료 |
| `update.bat` | 이 레포 프로세스 정지 → `git pull` + 서브모듈 + deps (끝나면 `manager.bat`) |
| `install.bat` | (최초 1회) 의존성 설치 |

> **봇 설정 파일과 update.bat (2026-10-08):** 봇의 살아 있는 설정 `webcloring-pdf\src\config\config.json`은
> 더 이상 git 추적 파일이 아니다(추적 템플릿은 `config.example.json`, 첫 실행 때 자동 복사). 그 전에는
> 매니저가 수집 작업을 그 파일에 쓰는 바람에 운용 PC에서 늘 '수정됨'이었고, `git submodule update`가
> 체크아웃을 조용히 거부해 **매니저만 새 버전, 봇은 옛 버전**인 상태가 생겼다(증상: 설정 화면에는
> "자동 검색 창 N=60"이 보이는데 실행 로그는 "스마트 필터링 모드"). 이제 update.bat이 ① 수정된
> config.json을 복사해 두고 ② 추적 파일을 되돌린 뒤 ③ 서브모듈을 갱신하고 ④ 복사본을 (이제 비추적인)
> config.json으로 되돌린다. 서브모듈 갱신이 실패하면 `[ERROR]`로 멈춘다 — 그때는
> `git -C webcloring-pdf status`로 원인을 보고 다시 돌린다. 갱신이 됐는지는
> `git -C webcloring-pdf log --oneline -1`이 최신 커밋인지로 확인한다.

API만 수동으로 띄울 때는 아래 명령과 동일하다:

```bash
python -m uvicorn api.main:app --host 0.0.0.0 --port 8000
```

화면(상태·문서 조회/Excel·수동 실행)은 Dashboard-Raw_material(8503) `/data-hub`가 담당한다.
문서 삭제/복원 등 관리 조작은 [API 통합 가이드 6장 curl 레시피](../api_integration_guide.md#6-관리-조작-curl-레시피-8502-폐지-후) 참조.

### 11.3 봇 실행 방법

| 방법 | 명령/조작 | 설명 |
|---|---|---|
| 1회 수동(콘솔) | `python main.py --auto` | 스크랩→Excel→백업 1회 (헤드리스) |
| 예약 | `python main.py --schedule` | 매일 지정 시간 (`AUTO_ENABLED=true` 필요) |
| 화면 트리거 | Dashboard-Raw_material `/data-hub` 수동 실행 (`POST /materials/run`) | 같은 PC에서 API가 `main.py --auto` 백그라운드 기동 |
| GUI | `python main.py` (인자 없음) | 봇 GUI (운용 PC에서는 비권장) |

### 11.4 수동 실행(`POST /materials/run`) 활성화 (선택)

웹에서 봇 프로세스를 띄우는 기능이라 **기본 비활성**. 켜려면 API 서버 환경에:

```env
MATERIALS_RUN_ENABLED=true
# uvicorn 파이썬에 봇 deps(selenium 등)가 없으면 봇 venv 파이썬 지정:
# MATERIALS_BOT_PYTHON=C:\path\to\webcloring-pdf\.venv\Scripts\python.exe
# 봇 위치가 repo의 webcloring-pdf 가 아니면:
# MATERIALS_BOT_DIR=C:\path\to\webcloring-pdf
```

- 봇 쪽 `src/config/api_backup_settings.json` 에 `base_url`(예: `http://localhost:8000`) + `enabled=true` 가 설정돼 있어야 봇이 실제로 백업을 POST 한다(봇 GUI "API 백업" 창 또는 파일 직접 편집).
- `MATERIALS_RUN_ENABLED` 가 false 면 수동 실행(`POST /materials/run`)은 503(비활성)으로 안전하게 거부된다. **목록·이력·다운로드는 설정과 무관하게 항상 동작**.

### 11.5 확인 / 점검

```bash
# 최근 백업/실행 이력
curl http://localhost:8000/materials/runs?limit=10

# 자재요청 목록(문서번호 날짜 기준)
curl "http://localhost:8000/materials?date_from=2026-06-01"
```

- "실행했는지"는 `GET /materials/runs` 또는 Dashboard-Raw_material `/data-hub` 상태로 확인(kind=backup/automation, status=success/failed).
- 봇 측 마지막 백업 시각·성공/실패 수: `src/config/api_backup_settings.json`, 실패 로그: `src/logs/backup_failures.log`.

### 11.6 장애 대응

| 증상 | 확인 | 조치 |
|---|---|---|
| `/data-hub` 목록 비어있음 | 봇이 백업을 보냈는가(`/materials/runs`) | 봇 `--auto` 실행, `api_backup_settings.json` base_url/enabled 확인 |
| 수동 실행 503(비활성) | `MATERIALS_RUN_ENABLED` | API 서버 env 에 true 설정 후 재기동 |
| 수동 실행 후 status=failed | run 의 `message`/exit_code, 봇 `automation.log` | `MATERIALS_BOT_PYTHON`(봇 deps 포함 venv) 지정, Chrome/Selenium 환경 확인 |
| "이미 실행 중 (Materials/Binder)" 409 | 이전 자동화 미완료 — **자재·바인더 어느 쪽이든** 실행 중이면 다른 쪽도 거부(2026-10 B-9, 포털 세션 공유) | 완료 대기 또는 봇 프로세스 종료 후 재시도. 6h 넘은 고아 running은 다음 트리거 때 자동 정리 |

### 11.7 수집 PDF 원격 열람 (네트워크 공유, 2026-10-14)

봇이 저장한 결재 문서 PDF를 운용 PC에 가지 않고 내 PC에서 꺼내 보는 방법. 코드 변경 없이 Windows 파일 공유만 쓴다.

- 원본 위치(운용 PC): `C:\Users\INTEROJO\Desktop\Server_API_new\webcloring-pdf\data\PDF` — `날짜\[키워드\]파일.pdf`
- 공유 주소: `\192.168.11.238\PDF` (읽기 전용)
- 접속 계정: 운용 PC 로컬 계정 `pdfreader` (읽기 전용 전용 계정). **비밀번호는 이 문서에 적지 않는다** — 담당자가 별도 보관.

**왜 전용 계정인가:** 운용 PC 기본 계정 `interojo`는 비밀번호가 없어 Windows가 네트워크 로그인을 막는다(시스템 오류 1327).
`interojo`에 비밀번호를 걸면 자동 로그인이 풀려 매니저·봇 자동 시작에 영향이 가므로, 공유용 계정을 따로 둔다.

#### 운용 PC 설정 (1회, 완료됨)

1. 폴더 공유: `PDF` 폴더 → 속성 → 공유 → 고급 공유 → "선택한 폴더 공유", 이름 `PDF`, 권한 `Everyone` = **읽기만**.
   (암호 보호 공유가 켜져 있으므로 Everyone이어도 운용 PC 계정 로그인이 필요하다.) 확인: cmd `net share`에 `PDF` 행.
2. 전용 계정 + 폴더 읽기 권한 (관리자 PowerShell):
   ```powershell
   $pw = ConvertTo-SecureString "<비밀번호>" -AsPlainText -Force
   New-LocalUser -Name "pdfreader" -Password $pw -PasswordNeverExpires -AccountNeverExpires -Description "PDF share read-only"
   icacls "C:\Users\INTEROJO\Desktop\Server_API_new\webcloring-pdf\data\PDF" /grant "pdfreader:(OI)(CI)RX"
   ```

#### 내 PC 연결 (PC마다 1회)

**일반 권한 창**에서 한다. 관리자 PowerShell에서 연결한 드라이브·자격 증명은 일반 탐색기에 안 보인다(실제로 겪음).

1. 비밀번호 저장: `cmdkey /add:192.168.11.238 /user:192.168.11.238\pdfreader /pass` (비밀번호 입력 프롬프트)
2. 드라이브 연결: 탐색기 → 내 PC → … → **네트워크 드라이브 연결** → 드라이브 `P:`, 폴더 `\192.168.11.238\PDF`,
   "로그인할 때 다시 연결" 체크. (또는 일반 cmd에서 `net use P: \192.168.11.238\PDF /persistent:yes`)
3. 탐색기 "내 PC"에 `P:`가 보이면 끝. 이후 재부팅해도 자동 연결된다.

#### 사용

- **열어 보기**: P:에서 더블클릭 — 운용 PC 원본을 네트워크로 읽어 보여 줄 뿐 내 PC에 남지 않는다(운용 PC가 꺼져 있으면 못 연다).
- **내려받기/압축**: 내 PC로 복사한 뒤 작업. P: 안에 압축 파일을 만들려 하면 거부 → "바탕화면에 만들기"로.
- **삭제·이름 변경·이동·추가는 불가** (의도). 원본은 봇이 다시 만들지 않으므로 지워야 하면 운용 PC에서 직접.

#### 문제 해결

| 증상 | 원인 | 조치 |
|---|---|---|
| 시스템 오류 1327 | 비밀번호 없는 계정(`interojo`)으로 접속 | `pdfreader` 계정으로 접속 |
| 시스템 오류 85 | 같은 창에 이미 P: 연결됨 | `net use P: /delete` 후 다시, 또는 탐색기 GUI로 연결 |
| 연결은 성공인데 탐색기에 P: 없음 / 주소 입력해도 무반응 | 관리자 창에서 연결함 | 관리자 창에서 `net use P: /delete`, 일반 탐색기에서 다시 연결 |
| 비밀번호를 다시 물음 | 저장된 자격 증명 없음/변경됨 | 제어판 → 자격 증명 관리자 → Windows 자격 증명에서 `192.168.11.238` 수정, 또는 `cmdkey` 재실행 |
| 운용 PC 이전·경로 변경 후 안 보임 | 공유·권한은 폴더 경로에 묶임 | 새 경로로 1·2단계 다시 (계정은 그대로 재사용) |
| `pdfreader` 비밀번호 분실 | — | 운용 PC 관리자 PowerShell: `Set-LocalUser -Name pdfreader -Password (Read-Host -AsSecureString)` 후 각 PC에서 `cmdkey` 재실행 |
