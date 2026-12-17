# merge-train の構造

指定した PR を 1 件ずつ「ベースブランチに追従（update branch）→ CI を待つ → マージ」の順に進める仕組みです。GitHub の merge queue（Team プランの private リポジトリでは使えない）の代わりに、`gh` と bash で同じことをします。

この README は人が仕組みを知るためのものです。エージェント（Claude Code・Codex）が従う手順は `SKILL.md` にあります。

## ファイル

| ファイル | 役割 |
|---|---|
| `SKILL.md` | エージェント向けの手順。いつ使うか、Approve の扱い、どのコマンドを打つか、何を報告するか |
| `scripts/merge-train.sh` | 本体。サブコマンドで、キューの操作と runner の起動・停止をする。人が直接使ってもよい |
| `README.md` | この説明 |

## 全体の流れ

```
 人 / エージェント
   │  add 250 251 159
   ▼
 merge-train.sh add ──① PR を確かめる（閉じている・Draft・チェックの失敗・レビューが必要・コンフリクト）
   │                  ② キューの後ろに足す
   │                  ③ runner が動いていなければ起動する
   ▼
 状態のディレクトリ（~/.local/state/merge-train/<owner>__<repo>/）
   queue ─────────────┐
                      ▼
 runner（merge-train.sh run、nohup で切り離したプロセス。リポジトリごとに 1 つ）
   loop:
     キューの先頭を取り出す → current に書く
     その PR を処理する（下の「1 件の処理」）
     results に結果を書く
     キューが空なら -i 分待つ。その間に足されなければ終わる
```

- `add` はいつでも実行できます。runner が動いていれば、その runner がキューの後ろを拾います。
- runner は、エージェントのセッションや端末とは切り離して動きます（`nohup`）。エージェントのコマンドの実行時間の上限にも縛られません。
- エージェントは `wait`（runner が終わるまで待つコマンド）をバックグラウンドで動かし、終わった通知を受けて結果を報告します（バックグラウンド実行ができるツールの場合）。`wait` が途中で切れても、runner は止まりません。

## 1 件の処理

runner は 30〜45 秒おきに `gh pr view` で PR の状態を見て、次のように動きます。

| PR の状態（`mergeStateStatus` など） | すること |
|---|---|
| `BEHIND`（ベースより古い） | `gh pr update-branch` を実行する。CI がやり直しになる |
| `BLOCKED`・`UNKNOWN`（CI 待ち・計算中） | 待つ |
| `CLEAN`・`HAS_HOOKS`・`UNSTABLE`（マージできる） | `gh pr merge --<方法>` を実行する（`-m`、既定 `merge`） |
| `MERGED` | 次の PR へ進む |
| 閉じている、Draft、チェックの失敗、レビューが必要、コンフリクト、`-t` 分を超えた、update branch が workflow scope の不足で失敗した | マージできなかったとして記録する。既定では runner を止める。`-k` なら外して次へ進む |

止まっても、残りのキューは消えません。直してから `start` で再開できます。

1 件ずつ進めるので、後ろの PR は「前の PR をマージした後の main」に追従してから CI を通します。merge queue と同じく、main に入るものは必ずその状態でテストされます。

## 状態のディレクトリ

`~/.local/state/merge-train/<owner>__<repo>/`（`MERGE_TRAIN_STATE` で変えられる）に、リポジトリごとに置きます。

| ファイル | 中身 |
|---|---|
| `queue` | これから処理する PR。1 行 1 件 |
| `current` | runner が処理中の PR |
| `started` | 処理中の PR を始めた時刻（`status` の経過時間に使う） |
| `pid` | runner のプロセス ID |
| `options` | runner を起動したときのオプション |
| `results` | 結果。追記のみ。`=== 開始` の行から下が「今回の結果」 |
| `log` | runner の出力。状態が変わったときと、10 分ごとに 1 行 |
| `merge-train.sh` | runner が実際に動かしているスクリプトのコピー |
| `lock` | キューを読み書きする間だけあるディレクトリ |

## コマンド

| コマンド | すること |
|---|---|
| `add -R <repo> [オプション] <PR>...` | 確かめてキューの後ろに足す。runner がなければ起動する |
| `status -R <repo>` | runner が動いているか、処理中の PR と経過時間、キュー、今回の結果、ログの末尾 |
| `wait -R <repo>` | runner が終わるまで待ち、今回の結果を出す |
| `remove -R <repo> <PR>...` | キューから外す。処理中の PR は外せない |
| `stop -R <repo>` | runner を止める。処理中の PR はキューの先頭に戻る |
| `start -R <repo> [オプション]` | 残ったキューで runner を起動し直す |

オプションは runner を起動するときに決まります（動いている runner には効きません）。

| オプション | 意味 | 既定 |
|---|---|---|
| `-m` | マージの方法（`merge`・`squash`・`rebase`） | `merge` |
| `-t` | PR 1 件の待ち時間の上限（分） | 60 |
| `-i` | キューが空になってから runner を終えるまで（分） | 10 |
| `-k` | マージできない PR を外して続ける（merge queue と同じ動き） | 止まる |

## 設計で決めたこと

- **runner はスクリプトのコピーを動かす**: bash は実行中もスクリプトのファイルを少しずつ読みます。動いている間に `merge-train.sh` を直すと runner が壊れるので、起動するときに状態のディレクトリへコピーします。
- **ロックは mkdir**: macOS に `flock` がないので、`mkdir` の成否でキューの読み書きを排他にします。10 秒取れなければ、残ったロックとみなして消します。
- **止めたらすぐ抜ける**: 待ちを `sleep & wait` にして、`stop` の TERM が sleep の終わりを待たずに効くようにしています。
- **macOS の `/bin/bash`（3.2）で動く**: 連想配列を使わない、空の配列は `${a[@]+"${a[@]}"}` で展開する、全角文字の直前の変数は `${var}` と書く。
- **使わないもの**: 管理者の権限でのマージ（`--admin`）と auto-merge（`--auto`）。strict な必須チェックでは update branch を自分で押す必要があるので、スクリプトで回します。
- **メモリ**: runner は bash 1 プロセス（約 2.5 MB）。`gh` は状態を見るたびに短く起動するだけです。

## merge queue との違い

| | merge queue | merge-train |
|---|---|---|
| テストする状態 | ベース＋前に並ぶ PR すべて（一時ブランチ） | ベース＋前の PR をマージした後（1 件ずつ） |
| CI の並列 | 前の PR の結果を待たずに、後ろも並べてテストする | 1 件ずつなので、全体で N 倍かかる |
| 失敗したとき | その PR を外し、後ろを組み直す | 既定は止まる。`-k` で外して続ける |
| 使える条件 | public か、Enterprise Cloud の private | `gh` が使えればどこでも |

## 知られている制約

- `.github/workflows/` を変える PR は、`gh` のトークンに `workflow` scope がないと update branch が失敗します。Renovate の PR なら、本文の rebase のチェックボックスに印を入れて Renovate に rebase させてから足します（手順は `SKILL.md`）。
- 動作を確かめたのは macOS（`/bin/bash` 3.2）です。Linux の bash でも動く書き方にしていますが、試していません。
- 1 件ずつ進めるので、PR が多いと時間がかかります。
