#!/usr/bin/env bash
# =====================================================================
# バックアップをサーバーの外（S3 互換のオブジェクトストレージ）にも置く
#   毎日 03:45 cron 想定（backup-db.sh / backup-files.sh のあと）
#
#   - 送るもの: BACKUP_DIR の下の書庫と、設定ファイル（.env など）を固めたもの
#   - 送る前に手元で暗号化する（rclone の crypt）。保管先からは中身を読めない
#   - 保管先では OFFSITE_KEEP_DAYS（既定 30 日）で消す
#   - 手元で消えたファイルを、保管先から消すことはしない（copy であって sync ではない）
#
#   設定（.env）: OFFSITE_S3_ENDPOINT / OFFSITE_S3_BUCKET / OFFSITE_S3_ACCESS_KEY_ID /
#     OFFSITE_S3_SECRET_ACCESS_KEY / OFFSITE_CRYPT_PASSWORD。どれも空なら何もせずに終わる。
#
#   ⚠️ OFFSITE_CRYPT_PASSWORD は、サーバーの外（パスワードマネージャ）にも控える。
#      失うと、保管先に残っていても戻せない。
#
# 使い方:
#   backup-offsite.sh              … 送る（cron）
#   backup-offsite.sh list         … 保管先にあるものを一覧する
#   backup-offsite.sh fetch <保管先のパス> <手元のディレクトリ>
#                                  … 取り出して復号する
# =====================================================================
set -euo pipefail

# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
load_env "${PLATFORM_DIR}/.env"

RCLONE_IMAGE="${RCLONE_IMAGE:-rclone/rclone:1.74.4}"
BACKUP_DIR="$(realpath -m "${BACKUP_DIR:-${PLATFORM_DIR}/../app/backup}")"
OFFSITE_KEEP_DAYS="${OFFSITE_KEEP_DAYS:-30}"
# 運用ダイジェスト（ops-digest.sh）が、最後に成功した時刻を読む
STATE_FILE="${BACKUP_DIR}/.offsite-last-success"
MODE="${1:-run}"

missing=()
for v in OFFSITE_S3_ENDPOINT OFFSITE_S3_BUCKET OFFSITE_S3_ACCESS_KEY_ID OFFSITE_S3_SECRET_ACCESS_KEY OFFSITE_CRYPT_PASSWORD; do
  [[ -n "${!v:-}" ]] || missing+=("$v")
done
if (( ${#missing[@]} == 5 )); then
  log "SKIP: OFFSITE_* が未設定なので、外部保管はしない"
  exit 0
fi
(( ${#missing[@]} == 0 )) || die "未設定の変数があります: ${missing[*]}"

# 秘密の値は引数に出さず、環境変数の名前だけを docker に渡す
export RCLONE_CONFIG_STORE_TYPE=s3
export RCLONE_CONFIG_STORE_PROVIDER="${OFFSITE_S3_PROVIDER:-Cloudflare}"
export RCLONE_CONFIG_STORE_REGION="${OFFSITE_S3_REGION:-auto}"
export RCLONE_CONFIG_STORE_ENDPOINT="${OFFSITE_S3_ENDPOINT}"
export RCLONE_CONFIG_STORE_ACCESS_KEY_ID="${OFFSITE_S3_ACCESS_KEY_ID}"
export RCLONE_CONFIG_STORE_SECRET_ACCESS_KEY="${OFFSITE_S3_SECRET_ACCESS_KEY}"
# バケットを作る権限を持たないキーでも使えるようにする
export RCLONE_CONFIG_STORE_NO_CHECK_BUCKET=true
export RCLONE_CONFIG_ENC_TYPE=crypt
export RCLONE_CONFIG_ENC_REMOTE="store:${OFFSITE_S3_BUCKET}"
# ファイル名は暗号化しない（保管先の画面で、いつの何かが分かるように）。中身は暗号化される
export RCLONE_CONFIG_ENC_FILENAME_ENCRYPTION=off
export RCLONE_CONFIG_ENC_DIRECTORY_NAME_ENCRYPTION=false
RCLONE_CONFIG_ENC_PASSWORD="$(printf '%s' "${OFFSITE_CRYPT_PASSWORD}" | docker run --rm -i --network none "${RCLONE_IMAGE}" obscure -)"
export RCLONE_CONFIG_ENC_PASSWORD

env_args=()
for v in $(compgen -e | grep '^RCLONE_CONFIG_'); do env_args+=(-e "$v"); done

# rclone_run [docker の引数...] -- <rclone の引数...>
rclone_run() {
  local opts=()
  while [[ "$1" != "--" ]]; do opts+=("$1"); shift; done
  shift
  docker run --rm -i -m "${OFFSITE_MEM_LIMIT:-256m}" ${OFFSITE_DOCKER_NETWORK:+--network "${OFFSITE_DOCKER_NETWORK}"} \
    "${env_args[@]}" "${opts[@]}" "${RCLONE_IMAGE}" --config /dev/null --transfers 2 --retries 3 "$@"
}

case "${MODE}" in
  list)
    rclone_run -- lsl enc:
    exit 0 ;;
  fetch)
    [[ $# -eq 3 ]] || die "使い方: $0 fetch <保管先のパス> <手元のディレクトリ>"
    mkdir -p "$3"
    rclone_run -v "$(realpath "$3"):/out" -- copy "enc:$2" /out
    log "OK: $2 -> $3"
    exit 0 ;;
  run) ;;
  *) die "使い方: $0 [run|list|fetch <保管先のパス> <手元のディレクトリ>]" ;;
esac

exec 9>"${TMPDIR:-/tmp}/backup-offsite.lock"
flock -n 9 || die "前の実行がまだ動いています"

# 一度も成功していないことが運用ダイジェストに出るよう、古い時刻の印を先に置く
[[ -e "${STATE_FILE}" ]] || touch -d @0 "${STATE_FILE}"

# ---- 1. 設定ファイル ------------------------------------------------
# .env が無いと、DB とファイルが残っていても元の構成に戻せない。
# 追加で要るものは OFFSITE_CONFIG_PATHS に、platform/ からの相対パスを空白区切りで書く。
config_paths=()
for p in .env host-secrets.env backup-files.targets ${OFFSITE_CONFIG_PATHS:-}; do
  if [[ -e "${PLATFORM_DIR}/${p}" ]]; then config_paths+=("${p}"); fi
done
TS="$(date +%Y%m%d_%H%M%S)"
log "設定ファイルを送る: ${config_paths[*]}"
tar -czf - -C "${PLATFORM_DIR}" --exclude='*.bak' --exclude='*.bak.*' "${config_paths[@]}" \
  | rclone_run -- rcat "enc:config/config_${TS}.tar.gz"

# ---- 2. 書庫 --------------------------------------------------------
# 保管日数より古いものは送らない（送ってもすぐ消えるため）
filter=(--max-age "${OFFSITE_KEEP_DAYS}d" --include '*.sql.gz' --include '*.tar.gz')
log "書庫を送る: ${BACKUP_DIR}"
rclone_run -v "${BACKUP_DIR}:/data:ro" -- copy /data enc: "${filter[@]}" --stats-one-line --stats 1h \
  || die "書庫を送れませんでした"

# 保管先の中身が手元と一致するか確かめる（復号したものと比べる）
rclone_run -v "${BACKUP_DIR}:/data:ro" -- cryptcheck /data enc: --one-way "${filter[@]}" \
  || die "保管先の中身が手元と一致しません"

# ---- 3. 古いものを消す ----------------------------------------------
rclone_run -- delete enc: --min-age "${OFFSITE_KEEP_DAYS}d"

touch "${STATE_FILE}"
log "done: $(rclone_run -- size enc: | tr '\n' ' ')"
