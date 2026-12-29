#!/bin/bash
# 公開 API を .NET 10 のイメージへ替える（docs/operations/2026-12-29-dotnet10-deploy.md の 3〜6節）。
# VPS で root として実行する: sudo -H bash deploy-dotnet10.sh check|apply|rollback
#   check    読み取りだけ
#   apply    check に合格したら取得・入れ替え・判定まで行い、不合格なら前のイメージへ戻す
#   rollback 前のイメージへ戻す
# DB・Caddy・Studio・volume には触れない。env や接続情報の中身は表示しない。
set -euo pipefail
umask 077
trap '' PIPE # 接続が切れて表示できなくても、切り戻しまで続ける

REPO=ghcr.io/m0o9l0v3/nexus-public-api-pg17-private
OLD=$REPO@sha256:1e1879ba46045ad450b68544af95f8bcc4138c0d30262c35856a5d8e6199f4db
NEW=$REPO@sha256:c8782b255ad9b02da183b462ed577805a2a517a1643ed7a24bd564781b4b446a
OLD_REV=c391095550945adae191756732020137d795db0f
NEW_REV=09b8ec06f4ebcffadb53cece4150d0ef74906fef
EDGE_SHA=83d107b948f8a3fc6d5f5ae38c3288aaf44581a0f3ad939412fd1935c324e558
STUDIO_SHA=a03d284f25a59bd943972e8da3ec03d1ed3e894cf0a9ed8c55c5e7b117c82648

DIR=${DIR:-/srv/nexus-edge-pg17}
ENV_EDGE=${ENV_EDGE:-/etc/nexus/pg17-edge.env}
ENV_STUDIO=${ENV_STUDIO:-/etc/nexus/pg17-studio.env}
STATE=${STATE:-/root/nexus-dotnet10}
BACKUP=$ENV_EDGE.before-dotnet10
LOG=$STATE/deploy.log

say() { printf '%s\n' "$*" 2>/dev/null || true; printf '%s %s\n' "$(date '+%F %T')" "$*" >> "$LOG"; }
die() { say "NG: $*"; exit 1; }
# shellcheck disable=SC1090
load() { set -a; . "$ENV_EDGE"; . "$ENV_STUDIO"; set +a; }
dc() { docker compose -p nexus-edge-pg17 -f compose.pg17-edge.yaml -f compose.pg17-studio.yaml "$@"; }
api() { dc ps -q public-api; }
running() { docker inspect -f '{{.Config.Image}} {{index .Config.Labels "org.opencontainers.image.revision"}}' "$(api)"; }
health() { docker inspect -f '{{.State.Health.Status}}' "$(dc ps -q "$1")"; }
others() { docker ps --no-trunc --format '{{.ID}} {{.Image}}' | grep -v "^$(api) " | sort; }
bundle_status() { # コンテナの中から DB を読む要求を送る。状態コードと版だけを返す
  docker exec "$(api)" curl -s -o /dev/null -w '%{http_code} %header{nexus-bundle-version}' http://127.0.0.1:8080/api/v2/bundle
}
# Studio の env に無い必須項目を補う。公開 API の入れ替えでは使われない値だが、compose の展開に要る。
# 地図の設定ディレクトリだけは、動いている studio-api の実際のマウント元を使う（env ファイルは書き換えない）。
fill_studio_env() {
  local name missing="" id
  if [ -z "${PG17_STUDIO_MAP_SETTINGS_DIR:-}" ]; then
    id=$(docker ps -q --filter label=com.docker.compose.project=nexus-edge-pg17 --filter label=com.docker.compose.service=studio-api)
    [ -n "$id" ] || die "studio-api のコンテナが見つからない"
    PG17_STUDIO_MAP_SETTINGS_DIR=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/etc/nexus-studio/map-validation"}}{{.Source}}{{end}}{{end}}' "$id")
    export PG17_STUDIO_MAP_SETTINGS_DIR
    [ -n "$PG17_STUDIO_MAP_SETTINGS_DIR" ] || die "動いている studio-api に地図の設定がマウントされていない"
    say "注意: Studio の env に PG17_STUDIO_MAP_SETTINGS_DIR が無い（行頭の定義 $(grep -c '^PG17_STUDIO_MAP_SETTINGS_DIR=' "$ENV_STUDIO" || true) 件、文字列 $(grep -c 'PG17_STUDIO_MAP_SETTINGS_DIR' "$ENV_STUDIO" || true) 件）。動いている studio-api のマウント元 $PG17_STUDIO_MAP_SETTINGS_DIR を使う"
  fi
  for name in $(grep -oh 'PG17_[A-Z_]*:?' compose.pg17-edge.yaml compose.pg17-studio.yaml | tr -d ':?' | sort -u); do
    [ -n "${!name:-}" ] || missing="$missing $name"
  done
  [ -z "$missing" ] || die "env に無い項目がある:$missing"
}
validate() {
  dc config --format json > "$STATE/$1.json"
  python3 scripts/validate-pg17-studio-edge.py --resolved "$STATE/$1.json" --env >> "$LOG" 2>&1 &&
    python3 scripts/validate-pg17-edge.py --env >> "$LOG" 2>&1
}

check() {
  echo "$EDGE_SHA  compose.pg17-edge.yaml" | sha256sum -c --status || die "compose.pg17-edge.yaml が手順書の版と違う"
  echo "$STUDIO_SHA  compose.pg17-studio.yaml" | sha256sum -c --status || die "compose.pg17-studio.yaml が手順書の版と違う"
  local s
  for s in public-api caddy studio-api studio-web; do
    [ "$(health "$s")" = healthy ] || die "$s が healthy ではない"
  done
  [ "$PG17_EDGE_PUBLIC_API_IMAGE" = "$OLD" ] || die "env のイメージが、戻し先の digest と違う"
  [ "$(running)" = "$OLD $OLD_REV" ] || die "動いている公開 API が、戻し先と違う（$(running)）"
  BEFORE=$(bundle_status)
  case $BEFORE in "200 "?*) ;; *) die "bundle を読めない（$BEFORE）" ;; esac
  say "OK: 事前確認（compose 2ファイル、4サービス healthy、今のイメージ ${OLD_REV:0:7}、bundle 版 ${BEFORE#200 }）"
}

rollback() {
  set +e
  trap '' HUP INT TERM
  [ -f "$BACKUP" ] && grep -qxF "PG17_EDGE_PUBLIC_API_IMAGE=$OLD" "$BACKUP" || { say "NG: 戻し先の env の控えが無いか、内容が違う"; return 1; }
  cp -p "$BACKUP" "$ENV_EDGE"
  load
  dc up -d --no-deps --wait public-api >> "$LOG" 2>&1
  if [ "$(running)" = "$OLD $OLD_REV" ] && [ "$(health public-api)" = healthy ]; then
    say "OK: 前のイメージ（.NET 8）へ戻した"
  else
    say "NG: 戻した後の公開 API が正常ではない。すぐに Claude へ知らせる"; return 1
  fi
}

on_exit() {
  local code=$?
  trap - EXIT
  if [ "$CHANGED" = 1 ]; then
    say "不合格のため、前のイメージへ戻す"
    rollback
    [ "$code" -ne 0 ] || code=1
  fi
  exit "$code"
}

apply() {
  check
  others > "$STATE/others-before.txt"
  say "イメージを取得する（動いているものは変わらない）"
  docker pull "$NEW" >> "$LOG" 2>&1 || die "イメージを取得できない（$LOG）"
  [ "$(docker image inspect -f '{{.Os}}/{{.Architecture}} {{.Config.User}} {{index .Config.Labels "org.opencontainers.image.revision"}}' "$NEW")" = "linux/amd64 1654 $NEW_REV" ] ||
    die "取得したイメージの platform・UID・revision が期待値と違う"
  say "OK: 取得したイメージ（linux/amd64、UID 1654、${NEW_REV:0:7}）"

  validate before || die "変更前の設定が検査に合格しない（$LOG）"
  cp -p "$ENV_EDGE" "$BACKUP"
  CHANGED=1
  trap on_exit EXIT
  trap 'exit 1' HUP INT TERM
  sed -i "s|^PG17_EDGE_PUBLIC_API_IMAGE=.*|PG17_EDGE_PUBLIC_API_IMAGE=$NEW|" "$ENV_EDGE"
  load
  [ "$PG17_EDGE_PUBLIC_API_IMAGE" = "$NEW" ] || die "env を書き換えられない"
  validate after || die "変更後の設定が検査に合格しない（$LOG）"
  [ "$(sed "s|$OLD|$NEW|" "$STATE/before.json")" = "$(cat "$STATE/after.json")" ] || die "digest 以外の設定も変わっている"
  say "OK: 設定の差は公開 API のイメージだけ"

  local start=$SECONDS
  dc up -d --no-deps --wait public-api >> "$LOG" 2>&1 || die "公開 API が healthy にならない（$LOG）"
  [ "$(running)" = "$NEW $NEW_REV" ] || die "動いているイメージが新しいものではない"
  local runtimes; runtimes=$(docker exec "$(api)" dotnet --list-runtimes)
  case $runtimes in *"Microsoft.AspNetCore.App 10.0."*) ;; *) die ".NET 10 で動いていない" ;; esac
  local after; after=$(bundle_status)
  [ "$after" = "$BEFORE" ] || die "bundle の応答が変わった（$BEFORE → $after）"
  say "OK: 入れ替え（healthy まで $((SECONDS - start)) 秒、bundle 版 ${after#200 }）"

  sleep "${SETTLE:-60}"
  [ "$(health public-api)" = healthy ] && [ "$(docker inspect -f '{{.RestartCount}}' "$(api)")" = 0 ] || die "公開 API が安定しない"
  local errors; errors=$(dc logs public-api 2>&1 | grep -cE ' (ERR|FTL)\]|Exception' || true)
  [ "$errors" = 0 ] || die "公開 API のログにエラーが $errors 行ある"
  CHANGED=0
  others | diff "$STATE/others-before.txt" - > /dev/null && say "OK: ほかのコンテナは変わっていない" || say "注意: ほかのコンテナに変化がある。Claude へ知らせる"
  rm -f "$STATE/before.json" "$STATE/after.json"
  say "完了: 公開 API は .NET 10 で動いている"
}

[ $# = 1 ] || { echo "使い方: $0 check|apply|rollback" >&2; exit 2; }
[ "$(id -u)" = 0 ] || { echo "root で実行する" >&2; exit 2; }
mkdir -p "$STATE"
cd "$DIR"
CHANGED=0
BEFORE=
load
fill_studio_env
case $1 in
  check) check ;;
  apply) apply ;;
  rollback) rollback ;;
  *) echo "使い方: $0 check|apply|rollback" >&2; exit 2 ;;
esac
