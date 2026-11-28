# 개인 GCP 프로젝트 측정 VM (tools/infra/gce_personal)

팀 Actions 러너(`tools/infra/gcp`, 예전 프로젝트)를 쓰지 않고, 개인 프로젝트에서 gcloud만으로 식당 1-1·1-2 반복 측정을 돌린다.
VM 한 대가 정해진 커밋을 받아 이미지·패키지를 한 번 빌드하고, 실행을 **한 번에 하나씩** 차례로 돌린다(주행 측정은 CPU를 나눠 쓰지 않는다).

```bash
export GCE_PROJECT=<프로젝트 ID>
export GCE_REF=$(git rev-parse upstream/dev)          # 본 측정 전체를 이 커밋 하나로
tools/infra/gce_personal/measure.sh plan               # 할 일·예상 비용 (GCP를 부르지 않는다)
tools/infra/gce_personal/measure.sh up --yes           # 돈이 나가기 시작한다
tools/infra/gce_personal/measure.sh status
tools/infra/gce_personal/measure.sh fetch runs_remeasure
python3 experiments/restaurant_demo/analyze.py runs_remeasure --out runs_remeasure/results.md   # 컨테이너에서
python3 experiments/restaurant_demo/aggregate.py runs_remeasure/results.json --out runs_remeasure/summary.md
```

예비 확인(계획 5장)은 `GCE_PREFIX=pilot GCE_SEEDS=201-203`처럼 폴더를 나눈다.

## 처음 한 번

- 결제가 연결된 프로젝트에서 Compute Engine API를 켠다: `gcloud services enable compute.googleapis.com --project <ID>` (켜는 것은 무료)
- 한도 확인: `gcloud compute regions describe asia-northeast3 --project <ID>`의 `CPUS`, `N2_CPUS`, `PREEMPTIBLE_CPUS`.
  무료 체험 계정은 동시에 vCPU 8개까지라 8코어 VM 1대만 뜬다. 여러 대를 쓰려면 결제 계정을 유료로 올린다(남은 크레딧은 그대로)

## 동작

| 단계 | 내용 |
| --- | --- |
| 줄 | `<시나리오> <라벨> <seed> <이름=값 ...>`. seed마다 장면 1-1·1-2의 켬·끔 4줄, 켬·끔을 번갈아 먼저 돈다 (`measure.sh jobs`로 본다) |
| VM 나누기 | `GCE_VMS=N`이면 seed를 VM에 돌아가며 나눈다. 같은 seed의 켬·끔은 같은 VM |
| 실행 | `run.py <시나리오> -n 1 --seed-base <seed> --label on|off --set ...` (기동 실패는 run.py가 다시 시도하고 `_failN`으로 남긴다) |
| 결과 | `gs://<버킷>/<prefix>/runs/<시나리오>-<라벨>/<실행 id>/` = `analyze.py`가 읽는 모양. 로그는 `<prefix>/logs/` |
| 이어 돌기 | 실행마다 `<prefix>/done/<시나리오>-<라벨>-s<seed>`를 남긴다. Spot 회수로 VM이 지워지면 `up --yes`를 다시 하면 done이 아닌 줄만 돈다 |
| 무효 다시 돌리기 | `aggregate.py`의 무효 목록에 있는 실행만 done 표시를 지우고 `up --yes` (계획 3.1: 무효만 다시) |

## 비용 안전장치

- Spot VM, 회수되면 삭제 (`--instance-termination-action DELETE`)
- 최대 수명 `GCE_MAX_HOURS`(기본 120시간)가 지나면 GCP가 VM을 지운다 (`--max-run-duration`)
- 줄을 다 돌면 VM이 스스로를 지운다. 디스크도 같이 지워진다. 남는 것은 버킷의 결과뿐이다
- `measure.sh down --yes`로 언제든 모두 지운다
- 예상 비용은 `plan`이 VM 시간 × 요금 추정(`GCE_USD_PER_H`)으로 낸다. 요금은 콘솔 가격표로 다시 확인한다
