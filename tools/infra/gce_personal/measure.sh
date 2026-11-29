#!/bin/bash
# 개인 GCP 프로젝트에서 식당 1-1·1-2 반복 측정을 Spot VM으로 돌린다 (팀 Actions 러너·Terraform 없이 gcloud만).
#
#   tools/infra/gce_personal/measure.sh plan            # 할 일과 예상 비용만 보여 준다 (GCP를 부르지 않는다)
#   tools/infra/gce_personal/measure.sh up --yes        # 버킷(없으면)과 VM을 만든다 = 돈이 나가기 시작한다
#   tools/infra/gce_personal/measure.sh status          # VM 목록, 끝난 실행 수, 로그 끝부분
#   tools/infra/gce_personal/measure.sh fetch <폴더>    # 결과를 내려받는다 (analyze.py runs/ 자리)
#   tools/infra/gce_personal/measure.sh down --yes      # 남은 VM을 모두 지운다
#
# 설정 (환경 변수):
#   GCE_PROJECT  프로젝트 ID (필수)
#   GCE_REF      돌릴 커밋 40자리 SHA (up에 필수). 본 측정은 dev 커밋 하나 (재측정 계획 3.1)
#   GCE_PREFIX   버킷 안 폴더·VM 이름 앞부분 (기본 remeasure). 예비 확인은 pilot처럼 따로
#   GCE_SEEDS    seed 범위 (기본 101-120). 예비 확인 201-203
#   GCE_SCENES   장면 (기본 "s11 s12")
#   GCE_DURATION 녹화 길이 s (기본 360, 계획 3.3)
#   GCE_ONLY     만들 VM 번호만 (예: "0" 또는 "1 2 3"). 줄 나누기는 GCE_VMS 그대로. GCE_KEEP_ON_FAIL=1이면 실패해도 VM을 남긴다(진단)
#   GCE_EXTRA_SET 모든 줄에 더할 이름=값 (공백 구분). 예: stop_at_order_phase=loading (핵심 요청이 싣기 시작하면 5 s 뒤 끝)
#   GCE_VMS      VM 수 (기본 1). seed를 VM에 나눠 같은 seed의 켬·끔은 같은 VM에서 돈다
#   GCE_MACHINE  기계 종류 (기본 n2-standard-8). 본 측정 전체를 같은 종류로
#   GCE_ZONE     (기본 asia-northeast3-a), GCE_DISK_GB (기본 100), GCE_MAX_HOURS VM 최대 수명 (기본 120)
#   GCE_BUCKET   (기본 <프로젝트>-amr-runs), GCE_REPO_URL (기본 원 레포 공개 주소)
#   GCE_USD_PER_H  VM 한 대 시간당 Spot 요금 추정 (기본: 기계 종류별 값, 콘솔에서 꼭 다시 확인)
#   GCE_RUN_H      실행 하나 시간 추정 (기본 1.3 = 360 s를 RTF 0.09로 + 기동)
# 비용 안전장치: Spot(회수되면 VM 삭제), --max-run-duration(GCE_MAX_HOURS 지나면 GCP가 VM 삭제),
#   일이 끝나면 VM이 스스로 삭제. 디스크는 VM과 같이 지워진다. 버킷의 결과만 남는다(GB당 월 약 0.02달러)
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"

cmd="${1:-plan}"; shift || true
yes=0; [ "${1:-}" = "--yes" ] && yes=1

PROJECT="${GCE_PROJECT:-}"
REF="${GCE_REF:-}"
PREFIX="${GCE_PREFIX:-remeasure}"
SEEDS="${GCE_SEEDS:-101-120}"
SCENES="${GCE_SCENES:-s11 s12}"
DURATION="${GCE_DURATION:-360}"
EXTRA_SET="${GCE_EXTRA_SET:-}"
VMS="${GCE_VMS:-1}"
MACHINE="${GCE_MACHINE:-n2-standard-8}"
ZONE="${GCE_ZONE:-asia-northeast3-a}"
DISK_GB="${GCE_DISK_GB:-100}"
MAX_HOURS="${GCE_MAX_HOURS:-120}"
BUCKET="${GCE_BUCKET:-${PROJECT}-amr-runs}"
REPO_URL="${GCE_REPO_URL:-https://github.com/5verflow-sogang/amr-fleet-system.git}"
RUN_H="${GCE_RUN_H:-1.3}"
case "$MACHINE" in
  n2-standard-8|n2d-standard-8|c2d-standard-8) default_price=0.14 ;;
  n2-standard-16|n2d-standard-16|c2d-standard-16) default_price=0.27 ;;
  *) default_price=0.30 ;;
esac
USD_PER_H="${GCE_USD_PER_H:-$default_price}"
LABEL_VALUE="$(echo "$PREFIX" | tr 'A-Z_.' 'a-z--')"

die() { echo "$*" >&2; exit 1; }
need_project() { [ -n "$PROJECT" ] || die "GCE_PROJECT를 정한다 (gcloud projects list)"; }

# 장면·켬끔 조건 (tools/harness/scenarios/demo_s11.yaml, demo_s12.yaml 머리말)
condition() {   # $1 장면 $2 on|off → --set 값들
  case "$1-$2" in
    s11-on) echo "cost_fn=congestion" ;;
    s11-off) echo "cost_fn=euclidean" ;;
    s12-on) echo "congestion_filter=keepout" ;;
    s12-off) echo "congestion_filter=none" ;;
    *) die "모르는 장면: $1" ;;
  esac
}

# VM k(0부터)의 줄: <시나리오> <라벨> <seed> <이름=값 ...>. 켬과 끔을 번갈아, seed마다 먼저 도는 쪽을 바꾼다 (계획 6장)
jobs_for() {
  local k="$1" lo="${SEEDS%-*}" hi="${SEEDS#*-}" i=0 seed scene first second mode
  for ((seed = lo; seed <= hi; seed++, i++)); do
    (( i % VMS == k )) || continue
    if (( seed % 2 )); then first=off; second=on; else first=on; second=off; fi
    for scene in $SCENES; do
      for mode in $first $second; do
        echo "demo_$scene $mode $seed $(condition "$scene" "$mode") duration_s=$DURATION${EXTRA_SET:+ $EXTRA_SET}"
      done
    done
  done
}

vm_name() { echo "amr-${LABEL_VALUE}-$1"; }

plan() {
  local total=0 k lines
  echo "프로젝트 ${PROJECT:-(미정)}, 커밋 ${REF:-(미정)}, 버킷 gs://$BUCKET/$PREFIX/"
  echo "VM ${VMS}대 × $MACHINE Spot ($ZONE), 디스크 ${DISK_GB} GB, 최대 수명 ${MAX_HOURS}시간"
  for ((k = 0; k < VMS; k++)); do
    lines=$(jobs_for "$k" | wc -l | tr -d ' ')
    total=$((total + lines))
    echo "  $(vm_name "$k"): 실행 ${lines}개, 첫 줄: $(jobs_for "$k" | head -1)"
  done
  local per_vm hours cost
  per_vm=$(( (total + VMS - 1) / VMS ))
  hours=$(awk -v n="$per_vm" -v h="$RUN_H" 'BEGIN { printf "%.0f", n * h + 1 }')   # +1: 이미지·패키지 빌드
  cost=$(awk -v v="$VMS" -v hr="$hours" -v p="$USD_PER_H" -v d="$DISK_GB" \
    'BEGIN { printf "%.1f", v * hr * (p + d * 0.1 / 730) }')
  echo "실행 ${total}개 (seed $SEEDS × 장면 [$SCENES] × 켬·끔), 한 대에 약 ${hours}시간"
  echo "예상 비용: 약 \$${cost} (VM 시간당 \$${USD_PER_H} 추정 + 디스크). 요금은 콘솔 가격표로 다시 확인할 것"
  (( hours < MAX_HOURS )) || echo "주의: 예상 시간이 최대 수명(${MAX_HOURS}시간)보다 길다. GCE_MAX_HOURS를 늘리거나 VM을 늘린다"
}

case "$cmd" in
  plan)
    plan ;;
  up)
    need_project
    [[ "$REF" =~ ^[0-9a-f]{40}$ ]] || die "GCE_REF는 커밋 40자리 SHA (예: git rev-parse upstream/dev)"
    plan
    (( yes )) || die "VM을 만들면 돈이 나간다. 위 계획과 비용을 확인했으면 up --yes"
    gcloud storage buckets describe "gs://$BUCKET" --project "$PROJECT" > /dev/null 2>&1 \
      || gcloud storage buckets create "gs://$BUCKET" --project "$PROJECT" --location "${ZONE%-*}" \
           --uniform-bucket-level-access
    tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
    for ((k = 0; k < VMS; k++)); do
      # GCE_ONLY="0 2": 이 번호 VM만 만든다 (줄 나누기는 GCE_VMS 그대로)
      if [ -n "${GCE_ONLY:-}" ] && [[ " $GCE_ONLY " != *" $k "* ]]; then continue; fi
      jobs_for "$k" > "$tmp/jobs_$k.txt"
      [ -s "$tmp/jobs_$k.txt" ] || continue
      gcloud compute instances create "$(vm_name "$k")" --project "$PROJECT" --zone "$ZONE" \
        --machine-type "$MACHINE" --provisioning-model SPOT --instance-termination-action DELETE \
        --max-run-duration "${MAX_HOURS}h" \
        --image-family debian-12 --image-project debian-cloud \
        --boot-disk-size "${DISK_GB}GB" --boot-disk-type pd-balanced \
        --scopes storage-rw,compute-rw --labels "amr-measure=$LABEL_VALUE" \
        --metadata "ref=$REF,bucket=$BUCKET,prefix=$PREFIX,repo_url=$REPO_URL,keep_on_fail=${GCE_KEEP_ON_FAIL:-0}" \
        --metadata-from-file "startup-script=$HERE/vm_startup.sh,jobs=$tmp/jobs_$k.txt"
    done ;;
  status)
    need_project
    gcloud compute instances list --project "$PROJECT" --filter "labels.amr-measure=$LABEL_VALUE" \
      --format "table(name,zone.basename(),status,creationTimestamp)"
    done_n=$(gcloud storage ls "gs://$BUCKET/$PREFIX/done/" 2>/dev/null | wc -l | tr -d ' ')
    echo "끝난 실행: $done_n"
    for log in $(gcloud storage ls "gs://$BUCKET/$PREFIX/logs/*.log" 2>/dev/null); do
      echo "== $log"; gcloud storage cat "$log" | tail -3
    done ;;
  fetch)
    need_project
    out="${1:-runs_$PREFIX}"
    mkdir -p "$out"
    gcloud storage cp -r "gs://$BUCKET/$PREFIX/runs/*" "$out/"
    echo "받음: $out (python3 experiments/restaurant_demo/analyze.py $out --out $out/results.md)" ;;
  down)
    need_project
    names=$(gcloud compute instances list --project "$PROJECT" --filter "labels.amr-measure=$LABEL_VALUE" \
      --format "value(name,zone.basename())")
    [ -n "$names" ] || { echo "지울 VM 없음"; exit 0; }
    echo "$names"
    (( yes )) || die "위 VM을 지우려면 down --yes"
    while read -r name zone; do
      gcloud compute instances delete "$name" --project "$PROJECT" --zone "$zone" --quiet
    done <<< "$names" ;;
  jobs)
    for ((k = 0; k < VMS; k++)); do echo "# $(vm_name "$k")"; jobs_for "$k"; done ;;
  *)
    sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
