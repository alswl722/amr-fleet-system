#!/bin/bash
# 측정 VM 시작 스크립트 (measure.sh up이 metadata startup-script로 넣는다).
# 공개 레포를 정해진 커밋으로 받아 이미지를 빌드하고, 컨테이너 하나에서 패키지를 한 번 빌드한 뒤
# 메타데이터 jobs의 줄을 차례로 하나씩 돌린다 (주행 측정은 CPU를 나눠 쓰지 않게 한 번에 하나).
# 실행 하나가 끝날 때마다 결과를 버킷에 올리고 done 표시를 남긴다. 다시 켜면 done인 줄은 건너뛴다 (Spot 회수 뒤 이어 돌기).
# 다 끝나면 VM이 스스로를 지운다. 로그: gs://<버킷>/<prefix>/logs/<VM 이름>.log, VM 안 /var/log/amr-measure.log
set -uo pipefail

md() { curl -fsS -H 'Metadata-Flavor: Google' "http://metadata.google.internal/computeMetadata/v1/instance/$1"; }
REF="$(md attributes/ref)"
BUCKET="$(md attributes/bucket)"
PREFIX="$(md attributes/prefix)"
REPO_URL="$(md attributes/repo_url)"
NAME="$(md name)"
ZONE="$(md zone | awk -F/ '{print $NF}')"
DEST="gs://$BUCKET/$PREFIX"
LOG=/var/log/amr-measure.log

log() {
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $*" | tee -a "$LOG"
  gcloud storage cp -q "$LOG" "$DEST/logs/$NAME.log" > /dev/null 2>&1 || true
}
finish() {
  if [[ "$1" == *실패* || "$1" == *없음* ]]; then
    { echo "--- 진단"; df -h / /var/lib/docker 2>&1; free -g; docker ps -a 2>&1; docker logs amrh 2>&1 | tail -20; } >> "$LOG" 2>&1
    if [ "$(md attributes/keep_on_fail 2>/dev/null)" = 1 ]; then
      log "끝: $1. keep_on_fail이라 VM을 남긴다 (최대 수명이 지나면 GCP가 지운다)"
      sleep infinity
    fi
  fi
  log "끝: $1. VM을 지운다"
  gcloud compute instances delete "$NAME" --zone "$ZONE" --quiet
  poweroff
}

log "시작 ref=$REF"
df -h / >> "$LOG" 2>&1
md attributes/jobs > /root/jobs.txt
apt-get update -qq && apt-get install -y -qq git > /dev/null
command -v docker > /dev/null || curl -fsSL https://get.docker.com | sh > /dev/null

if [ ! -d /repo/.git ]; then
  git clone -q "$REPO_URL" /repo || finish "레포 받기 실패"
fi
git -C /repo fetch -q origin "$REF" 2>/dev/null || true
git -C /repo checkout -q "$REF" || finish "커밋 $REF 없음"
log "커밋 $(git -C /repo rev-parse --short HEAD)"

if ! docker image inspect amr-fleet-system:latest > /dev/null 2>&1; then
  log "이미지 빌드"
  docker build -q -f /repo/docker/Dockerfile --target base -t amr-fleet-system:latest /repo > /root/image_build.log 2>&1 \
    || { tail -30 /root/image_build.log | tee -a "$LOG"; finish "이미지 빌드 실패"; }
fi

# docker_run.sh의 컨테이너와 같은 설정: --init, shm 1 GB, 전용 네트워크, 레포를 /repo에
docker network create amr-harness > /dev/null 2>&1 || true
docker rm -f amrh > /dev/null 2>&1 || true
docker run -d --name amrh --init --shm-size=1g --network amr-harness -e HARNESS_IMAGE=amr-fleet-system:latest \
  -e HARNESS_RUNNER_MACHINE="$(md machine-type | awk -F/ '{print $NF}')" \
  -v /repo:/repo -w /repo amr-fleet-system:latest sleep infinity >> "$LOG" 2>&1 || finish "컨테이너 실행 실패"
df -h / >> "$LOG" 2>&1
SRC='for s in /opt/teb_ws/install/setup.bash /opt/tracing_ws/install/setup.bash /opt/ros/${ROS_DISTRO:-humble}/setup.bash; do
  if [ -f $s ]; then source $s; break; fi; done'
log "패키지 빌드 (amr_bringup까지)"
docker exec amrh bash -c "$SRC
  git config --global --add safe.directory /repo
  colcon build --base-paths src --build-base /tmp/harness_ws/build --install-base /tmp/harness_ws/install \
    --packages-up-to amr_bringup --cmake-args -DCMAKE_BUILD_TYPE=RelWithDebInfo > /tmp/harness_build.log 2>&1" >> "$LOG" 2>&1 \
  || { docker exec amrh tail -30 /tmp/harness_build.log >> "$LOG" 2>&1; finish "패키지 빌드 실패"; }

OUT=/repo/results_vm
total=$(grep -cv '^\s*\(#\|$\)' /root/jobs.txt)
n=0
# 줄: <시나리오> <라벨> <seed> [이름=값 ...]
# 줄은 fd 3으로 읽는다 (안에서 부르는 docker·gcloud가 표준 입력을 먹지 않게)
while read -r scenario label seed rest <&3; do
  case "$scenario" in ''|'#'*) continue ;; esac
  n=$((n + 1))
  key="${scenario}-${label}-s${seed}"
  if gcloud storage ls "$DEST/done/$key" > /dev/null 2>&1; then
    log "[$n/$total] $key 이미 끝남, 건너뜀"
    continue
  fi
  sets=""
  for kv in $rest; do sets="$sets --set $kv"; done
  log "[$n/$total] $key 시작 ($rest)"
  docker exec amrh bash -c "$SRC
    source /tmp/harness_ws/install/setup.bash
    python3 tools/harness/run.py $scenario -n 1 --seed-base $seed --label $label $sets --out $OUT" \
    < /dev/null > "/root/run_$key.log" 2>&1
  code=$?
  # analyze.py가 읽는 경로: runs/<시나리오>-<라벨>/<실행 id>/
  for d in "$OUT/${scenario}-${label}"_*; do
    [ -d "$d" ] || continue
    gcloud storage cp -q -r "$d" "$DEST/runs/${scenario}-${label}/" && rm -rf "$d"
  done
  gcloud storage cp -q "/root/run_$key.log" "$DEST/logs/$NAME/" > /dev/null 2>&1 || true
  rm -f "$OUT"/summary_*.md
  echo "exit=$code $(date -u +%Y-%m-%dT%H:%M:%SZ)" | gcloud storage cp -q - "$DEST/done/$key"
  log "[$n/$total] $key 끝 (run.py 종료 코드 $code)"
done 3< /root/jobs.txt

finish "줄 ${total}개 모두 처리"
