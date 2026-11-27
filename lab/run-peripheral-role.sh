#!/usr/bin/env bash
# iOS peripheral 역할 device 실행 진입점(lab/peripheral-role.md). 루트의 lab/peripheral-role.sh 가 부른다.
#   ios/lab/run-peripheral-role.sh target      <contract 폴더> <주소:포트>   # 시험 대상: CONTRACT|ios|… 줄을 표준 출력에
#   ios/lab/run-peripheral-role.sh counterpart <contract 폴더> <주소:포트>   # 상대 agent: 중계가 끊길 때까지 산다
#   DEVICE_ID=<id> …   # 기본은 iPhone XR.  BLE_DEVICE_ONLY=<id>,<id> …   # target 시나리오 고르기
# 원본 출력은 DeviceTests/build/peripheral-role-<역할>.log.
# 종료 코드: 0 PASS(counterpart 는 정상 종료), 1 FAIL 이 있음, 2 준비 문제(기기·빌드·서명·권한·접속 등).
# 호스트 앱은 블루투스 · 로컬 네트워크 권한을 받은 번들 ID 를 재사용하고 지우지 않는다
set -uo pipefail

if [[ $# -ne 3 || ( "$1" != target && "$1" != counterpart ) || ! -d "$2/peripheral-role/scenarios" ]]; then
  echo "사용법: $0 <target|counterpart> <contract 폴더> <주소:포트>" >&2
  exit 2
fi
ROLE="$1"
CONTRACT="$(cd "$2" && pwd)"
RELAY="$3"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEVICE_ID="${DEVICE_ID:-00008020-0008642C1138003A}"   # iPhone XR
PROJECT_DIR="$ROOT/DeviceTests"
BUILD="$PROJECT_DIR/build"
LOG="$BUILD/peripheral-role-$ROLE.log"
if [[ "$ROLE" == target ]]; then SCHEME=PeripheralRoleTarget; else SCHEME=PeripheralRoleCounterpart; fi

mkdir -p "$BUILD"
if ! xcrun devicectl list devices --json-output "$BUILD/devices.json" > /dev/null 2>&1 \
  || ! grep -q "\"$DEVICE_ID\"" "$BUILD/devices.json"; then
  echo "기기 $DEVICE_ID 를 찾지 못했다(연결·신뢰·잠금 해제 확인)" >&2
  exit 2
fi

# 기기는 Mac 경로를 못 읽으므로 계약 폴더를 시험 번들 리소스 자리에 복사한다(대상만 읽는다. 상대는 gatt 를 prepare 로 받는다)
mkdir -p "$PROJECT_DIR/RoleContract"
find "$PROJECT_DIR/RoleContract" -mindepth 1 ! -name .gitkeep -delete
cp -R "$CONTRACT/peripheral-role" "$PROJECT_DIR/RoleContract/" || exit 2
cp "$CONTRACT/failure-codes.json" "$CONTRACT/peripheral-failure-codes.json" "$PROJECT_DIR/RoleContract/" || exit 2

cd "$PROJECT_DIR" || exit 2
xcodegen generate --quiet || { echo "xcodegen 실패" >&2; exit 2; }

vars=("TEST_RUNNER_BLE_RELAY=$RELAY")
[[ -n "${BLE_DEVICE_ONLY:-}" ]] && vars+=("TEST_RUNNER_BLE_DEVICE_ONLY=$BLE_DEVICE_ONLY")
env "${vars[@]}" xcodebuild test -project ContractDeviceTests.xcodeproj -scheme "$SCHEME" \
  -destination "id=$DEVICE_ID" -derivedDataPath "$BUILD/dd" -allowProvisioningUpdates > "$LOG" 2>&1
build_code=$?

if [[ "$ROLE" == counterpart ]]; then
  if grep -q 'COUNTERPART|ios|relay closed' "$LOG"; then exit 0; fi
  echo "상대 agent 가 정상 종료하지 않았다(xcodebuild 종료 $build_code). 원본: $LOG" >&2
  grep -E 'error:|relay connect' "$LOG" | head -5 >&2
  exit 2
fi

grep -o 'CONTRACT|.*' "$LOG" || true
verdicts="$(grep -c 'CONTRACT|ios|.*|verdict|' "$LOG" || true)"
failed="$(grep -c 'CONTRACT|ios|.*|verdict|FAIL' "$LOG" || true)"
if [[ "$verdicts" -eq 0 ]]; then
  echo "시나리오 기록이 없다(xcodebuild 종료 $build_code). 원본: $LOG" >&2
  grep -E 'error:|relay connect' "$LOG" | head -5 >&2
  exit 2
fi
if [[ "$failed" -gt 0 || "$build_code" -ne 0 ]]; then
  exit 1
fi
exit 0
