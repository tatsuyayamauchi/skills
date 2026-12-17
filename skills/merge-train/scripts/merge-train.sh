#!/bin/bash
# 指定した PR を順に、ベースブランチに追従させ（update branch）、CI を待ってマージする。
# キューをファイルに持ち、動いている途中でも PR を後ろに足せる（GitHub の merge queue に近い使い方）。
#
# 使い方:
#   merge-train.sh add    -R <owner/repo> [-m merge|squash|rebase] [-t 分] [-i 分] [-k] <PR番号>...
#                                  確かめてからキューの後ろに足す。runner が動いていなければ切り離して起動する。
#   merge-train.sh status -R <owner/repo>   runner、処理中の PR、キュー、結果、ログの末尾を出す
#   merge-train.sh wait   -R <owner/repo>   runner が終わるまで待ち、今回の結果を出す
#   merge-train.sh remove -R <owner/repo> <PR番号>...   キューから外す（処理中の PR は外せない。stop を使う）
#   merge-train.sh stop   -R <owner/repo>   runner を止める。処理中の PR はキューの先頭に戻す
#   merge-train.sh start  -R <owner/repo> [-m] [-t] [-i] [-k]   キューが残っていれば runner を起動する（止まった後の再開）
#   merge-train.sh -R <owner/repo> ... <PR番号>...   add と同じ（以前の呼び方）
#
# オプション（runner を起動するときに決まる。動いている runner には効かない）:
#   -m マージの方法（既定 merge） -t PR ごとの待ち時間の上限（分、既定 60）
#   -i キューが空になってから終えるまでの待ち時間（分、既定 10） -k マージできない PR を外して続ける（既定は止まる）
# add の -k は、確かめてマージできない PR があったときに、残りだけを足す（-k がなければ 1 件も足さない）。
#
# 止まる・外す条件: 閉じている、Draft、チェックの失敗、レビューが必要、コンフリクト、上限時間を超えた、
#   update branch が再試行しても通らないエラー（workflow scope の不足）で失敗した。
#   止まったとき、残りのキューはそのまま残る（start か add で再開する）。
#
# 状態は ${MERGE_TRAIN_STATE:-${XDG_STATE_HOME:-~/.local/state}/merge-train}/<owner>__<repo>/ に置く:
#   queue（1 行 1 PR）、current（処理中の PR）、pid、options、results（結果、追記のみ）、log（runner の出力）。
# macOS の /bin/bash（3.2）で動くように書く（連想配列を使わない、空の配列は ${a[@]+"${a[@]}"} で展開する、flock がないので mkdir でロックする）。
set -u
self="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"

cmd=add
case "${1:-}" in add | status | wait | remove | stop | start | run) cmd=$1; shift ;; esac

repo="" method="merge" timeout_min=60 idle_min=10 keep_going=0
usage() {
  sed -n '5,14p' "$self" | sed 's/^# \{0,1\}//' >&2
  exit 2
}
while getopts "R:m:t:i:k" o; do
  case "$o" in
    R) repo="$OPTARG" ;;
    m) method="$OPTARG" ;;
    t) timeout_min="$OPTARG" ;;
    i) idle_min="$OPTARG" ;;
    k) keep_going=1 ;;
    *) usage ;;
  esac
done
shift $((OPTIND - 1))
[ -n "$repo" ] || usage
case "$method" in merge | squash | rebase) ;; *) usage ;; esac

dir="${MERGE_TRAIN_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/merge-train}/${repo//\//__}"
mkdir -p "$dir"
queue=$dir/queue current=$dir/current pidf=$dir/pid optf=$dir/options results=$dir/results logf=$dir/log lockd=$dir/lock
touch "$queue" "$results"

log() { echo "$(date +%H:%M:%S) $*"; }

# キューの読み書きは add・remove・runner がぶつかるので、mkdir の成否でロックする。10 秒取れなければ前のロックが残ったとみなして消す。
lock() {
  local n=0
  until mkdir "$lockd" 2>/dev/null; do
    n=$((n + 1))
    if [ $n -gt 100 ]; then rm -rf "$lockd"; n=0; fi
    sleep 0.1
  done
}
unlock() { rmdir "$lockd" 2>/dev/null; }

# pid ファイルのプロセスが、このスクリプトの runner として生きているか（pid の再利用で別のプロセスを見ないように、コマンドも見る）。
runner_alive() {
  local pid
  [ -f "$pidf" ] || return 1
  pid=$(cat "$pidf" 2>/dev/null) # runner が終わる瞬間に消えることがある
  [ -n "$pid" ] && ps -p "$pid" -o command= 2>/dev/null | grep -q "merge-train.sh run"
}

# PR の状態を「state mergeStateStatus reviewDecision isDraft 失敗したチェック」の 1 行で返す。
# チェックの名前には空白が入りうるので、最後に置く（read の最後の変数が残りをすべて受け取る）。
# reviewDecision は、レビューが必須でないリポジトリでは null でなく空文字で返るので、"-" に置き換えて列がずれないようにする。
fetch() {
  gh pr view "$1" -R "$repo" --json state,isDraft,mergeStateStatus,reviewDecision,statusCheckRollup \
    -q '"\(.state) \(.mergeStateStatus) \(if (.reviewDecision // "") == "" then "-" else .reviewDecision end) \(.isDraft) \([.statusCheckRollup[]? | select((.conclusion // "") | test("FAILURE|CANCELLED|TIMED_OUT|ACTION_REQUIRED|STARTUP_FAILURE")) | .name] | join(","))"'
}

# 待っても解消しない状態なら、その理由を出力する（マージ済みは呼ぶ側で先に扱う）。
blocker() {
  local state=$1 mss=$2 review=$3 draft=$4 failed=$5
  if [ "$state" = CLOSED ]; then echo "閉じられている"; return; fi
  if [ "$draft" = true ] || [ "$mss" = DRAFT ]; then echo "Draft になっている"; return; fi
  if [ -n "$failed" ]; then echo "チェックが失敗している（${failed}）"; return; fi
  case "$review" in CHANGES_REQUESTED | REVIEW_REQUIRED) echo "レビューが必要（${review}）"; return ;; esac
  if [ "$mss" = DIRTY ]; then echo "コンフリクトがある"; return; fi
}

# runner の待ち。sleep を前面で動かすと、stop の TERM を受けても sleep が終わるまで trap が動かないので、wait で待つ。
nap() { sleep "$1" & wait $!; }

record() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$results"; }

# 最後に runner を起動してからの結果を出す。
last_results() { awk '/ === 開始/ { buf = "" } { buf = buf $0 "\n" } END { printf "%s", buf }' "$results"; }

start_runner() {
  if runner_alive; then
    log "runner はすでに動いている（pid $(cat "$pidf")、$(cat "$optf" 2>/dev/null)）。オプションは動いている runner のものが使われる"
    return
  fi
  if [ ! -s "$queue" ]; then log "キューが空なので runner は起動しない"; return; fi
  local args=(run -R "$repo" -m "$method" -t "$timeout_min" -i "$idle_min")
  [ "$keep_going" -eq 1 ] && args+=(-k)
  # bash は実行中もスクリプトを少しずつ読むので、動いている間に元のファイルを書き換えると runner が壊れる。
  # 状態のディレクトリへコピーし、それを動かす（一時ファイルに書いてから mv で置き換え、動いている runner のファイルを途中で変えない）。
  cp "$self" "$dir/merge-train.sh.tmp" && mv "$dir/merge-train.sh.tmp" "$dir/merge-train.sh"
  # エージェントのセッションや端末が終わっても動き続けるよう、nohup で切り離す。
  nohup "$dir/merge-train.sh" "${args[@]}" >> "$logf" 2>&1 < /dev/null &
  disown 2>/dev/null
  # pid は runner が自分で書くので、書かれるまで待ってから戻る（すぐ後の wait・status が「止まっている」と見ないように）。
  local n=0
  until runner_alive || [ $n -ge 50 ]; do sleep 0.1; n=$((n + 1)); done
  log "runner を起動した（pid $!、ログ: ${logf}）"
}

show_queue() { log "キュー: $(tr '\n' ' ' < "$queue")"; }

# 1 件をマージまで進める。マージできたら 0。できなければ理由を $reason に入れて 1。
reason=""
process_pr() {
  local pr=$1 deadline info state mss review draft failed out started last="" last_logged=0 now
  started=$(date +%s)
  deadline=$((started + timeout_min * 60))
  log "=== #$pr $(gh pr view "$pr" -R "$repo" --json title -q .title 2>/dev/null)"
  while :; do
    if [ "$(date +%s)" -gt "$deadline" ]; then
      reason="${timeout_min} 分たってもマージできない"; return 1
    fi
    info=$(fetch "$pr") || { nap 30; continue; }
    read -r state mss review draft failed <<< "$info"
    # 同じ状態が続く間は出さない。ただし 10 分ごとに、動いていることがわかるよう 1 行出す。
    now=$(date +%s)
    if [ "$info" != "$last" ] || [ $((now - last_logged)) -ge 600 ]; then
      log "#$pr state=$state merge=$mss review=$review${failed:+ failed=$failed}（$(((now - started) / 60)) 分経過）"
      last=$info last_logged=$now
    fi
    if [ "$state" = MERGED ]; then log "#$pr: マージ済み（$(((now - started) / 60)) 分）"; return 0; fi
    reason=$(blocker "$state" "$mss" "$review" "$draft" "${failed:-}")
    if [ -n "$reason" ]; then return 1; fi
    case "$mss" in
      BEHIND)
        if out=$(gh pr update-branch "$pr" -R "$repo" 2>&1); then
          log "#$pr: update branch"
        else
          case "$out" in
            # .github/workflows/ を変える PR は、トークンに workflow scope がないと何度やっても通らない。
            *"refusing to allow"*workflow*)
              reason="update branch が workflow scope の不足で失敗した: $out"; return 1 ;;
          esac
          log "#$pr: update branch に失敗したので再試行する: $out"
        fi
        nap 45 ;;
      CLEAN | HAS_HOOKS | UNSTABLE)
        if gh pr merge "$pr" -R "$repo" "--$method"; then log "#$pr: マージを実行"; fi
        nap 15 ;;
      *) nap 30 ;; # BLOCKED（チェック待ち）、UNKNOWN（計算中）など
    esac
  done
}

case "$cmd" in
  add)
    [ $# -gt 0 ] || usage
    log "=== 確かめる"
    ok=() ng=()
    for pr in "$@"; do
      if ! info=$(fetch "$pr"); then ng+=("#$pr: 情報を取れない"); continue; fi
      read -r state mss review draft failed <<< "$info"
      log "#$pr state=$state merge=$mss review=$review${failed:+ failed=$failed}"
      if [ "$state" = MERGED ]; then log "#$pr: マージ済みなので飛ばす"; continue; fi
      r=$(blocker "$state" "$mss" "$review" "$draft" "${failed:-}")
      if [ -n "$r" ]; then ng+=("#$pr: $r"); else ok+=("$pr"); fi
    done
    for s in ${ng[@]+"${ng[@]}"}; do log "足さない: $s"; done
    if [ ${#ng[@]} -gt 0 ] && [ "$keep_going" -eq 0 ]; then
      log "マージできない PR があるので、1 件も足さない（残りだけ足すなら -k）"
      exit 1
    fi
    lock
    for pr in ${ok[@]+"${ok[@]}"}; do
      if grep -qx "$pr" "$queue" || [ "$(cat "$current" 2>/dev/null)" = "$pr" ]; then
        log "#$pr: すでにキューにある"
      else
        echo "$pr" >> "$queue"; log "#$pr: キューに足した"
      fi
    done
    unlock
    show_queue
    start_runner
    [ ${#ng[@]} -eq 0 ]
    ;;

  start)
    show_queue
    start_runner
    ;;

  status)
    if runner_alive; then log "runner: 動いている（pid $(cat "$pidf")、$(cat "$optf" 2>/dev/null)）"; else log "runner: 止まっている"; fi
    if [ -s "$current" ]; then
      log "処理中: #$(cat "$current" 2>/dev/null)（$((($(date +%s) - $(cat "$dir/started" 2>/dev/null || date +%s)) / 60)) 分経過）"
    else
      log "処理中: なし"
    fi
    show_queue
    echo "--- 今回の結果"; last_results
    echo "--- ログの末尾（${logf}）"; tail -n 15 "$logf" 2>/dev/null
    ;;

  wait)
    while runner_alive; do sleep 30; done
    log "runner は止まっている"
    show_queue
    echo "--- 今回の結果"; last_results
    echo "--- ログの末尾（${logf}）"; tail -n 5 "$logf" 2>/dev/null
    ;;

  remove)
    [ $# -gt 0 ] || usage
    lock
    for pr in "$@"; do
      if [ "$(cat "$current" 2>/dev/null)" = "$pr" ]; then
        log "#$pr: 処理中なので外せない（stop で止めてから remove する）"
      elif grep -qx "$pr" "$queue"; then
        grep -vx "$pr" "$queue" > "$queue.tmp"; mv "$queue.tmp" "$queue"; log "#$pr: キューから外した"
      else
        log "#$pr: キューにない"
      fi
    done
    unlock
    show_queue
    ;;

  stop)
    if runner_alive; then kill "$(cat "$pidf")"; log "runner を止めた"; else log "runner は動いていない"; fi
    ;;

  run)
    # runner の本体。add・start から切り離して起動される。
    lock
    if runner_alive; then unlock; log "別の runner が動いているので終える"; exit 0; fi
    echo $$ > "$pidf"
    echo "-m $method -t $timeout_min -i $idle_min$([ "$keep_going" -eq 1 ] && echo ' -k')" > "$optf"
    unlock
    pr=""
    finish() {
      lock
      # 処理中に止められたら、その PR をキューの先頭に戻す。
      if [ -s "$current" ]; then { cat "$current"; cat "$queue"; } > "$queue.tmp"; mv "$queue.tmp" "$queue"; fi
      rm -f "$current" "$pidf"
      unlock
    }
    trap 'log "止められた"; record "止められた"; finish; exit 1' TERM INT HUP
    record "=== 開始（${repo}、$(cat "$optf")）"
    log "=== 開始（${repo}、$(cat "$optf")）"
    idle_since=$(date +%s)
    while :; do
      lock
      pr=$(head -n 1 "$queue")
      if [ -n "$pr" ]; then
        tail -n +2 "$queue" > "$queue.tmp"; mv "$queue.tmp" "$queue"
        echo "$pr" > "$current"; date +%s > "$dir/started"
      fi
      unlock
      if [ -z "$pr" ]; then
        if [ $(($(date +%s) - idle_since)) -ge $((idle_min * 60)) ]; then
          log "キューが空になって ${idle_min} 分たったので終える"; record "=== 終了（キューが空）"; break
        fi
        nap 20; continue
      fi
      if process_pr "$pr"; then
        record "マージした: #$pr"
      else
        log "#$pr: $reason"
        record "マージできなかった: #$pr: $reason"
        if [ "$keep_going" -eq 0 ]; then
          rm -f "$current"
          log "止める。残りのキューはそのまま（start か add で再開する）"; record "=== 止まった（#${pr}）"
          finish; exit 1
        fi
        log "#$pr を外して次へ進む"
      fi
      rm -f "$current"
      idle_since=$(date +%s)
    done
    finish
    ;;
esac
