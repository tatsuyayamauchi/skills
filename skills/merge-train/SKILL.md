---
name: merge-train
description: 指定した GitHub の PR を順にマージする（merge queue の代わり）。ベースブランチより古ければ update branch を押し、必須チェックが通ってマージできる状態になったら gh pr merge する。キューをファイルに持ち、動いている途中でも PR を足せる。チェックの失敗・コンフリクト・レビュー待ちで止まって報告する。「この PR を順にマージして」「監視してマージして」「update branch してマージして」と頼まれたとき、動いている merge-train に「この PR も足して」「キューから外して」「止めて」「今どうなってる」と頼まれたときに使う。
---

# PR を順にマージする

ユーザーが指定した PR を、1 つずつ「ベースブランチに追従 → CI を待つ → マージ」の順に進める。必須チェックに「マージ前にブランチを最新にする」（strict）があると、1 つマージするたびに残りの PR が古くなる。手で update branch とマージを繰り返す手間をなくす。仕組みは同じディレクトリの `README.md` にある。

スクリプトは、このスキルのディレクトリ（この `SKILL.md` があるディレクトリ）の `scripts/merge-train.sh`。以下では `$S` と書く。実行するときは絶対パスにする。

前提: `gh` で対象のリポジトリにログインしていて、PR をマージできる権限がある。`bash`（macOS の 3.2 でも可）と `jq` 相当の `gh -q` が使える。

## 0. 確かめる

- 対象のリポジトリ（`owner/repo`）と PR の番号を、ユーザーの指示から決める。番号が曖昧なら聞く。順番は指示どおり。指示がなければ番号の小さい順。
- 各 PR を `gh pr view <番号> -R <repo> --json number,title,state,baseRefName,mergeStateStatus,files` で見て、一覧を示す。
  - すでにマージ済み・閉じている PR は除く。
  - ベースが本番に出るブランチ（`release`・`production` など）の PR は、マージで本番にデプロイされうる。指示の中で明示されていなければ、ユーザーに確かめてから含める。
- マージの方法はリポジトリの決まりに合わせる。リポジトリの設定（`gh api repos/<repo>` の `allow_merge_commit`・`allow_squash_merge`・`allow_rebase_merge`）か、ルールセットの `allowed_merge_methods` で確かめ、`-m` に渡す。
- マージは外に出る操作。ユーザーが「マージして」と指示したことを、指定した PR のマージの同意として扱う。指定にない PR はマージしない。
- 承認の記録を残したいとユーザーが言っている、またはレビューが必須のリポジトリなら、`add` する前に Approve を確かめる。
  - まず、すでに Approve されているかを見る: `gh pr view <番号> -R <repo> --json reviews -q '[.reviews[] | select(.state == "APPROVED") | .author.login] | unique | join(",")'`。誰かの Approve があれば、重ねて Approve しない。
  - なければ、ユーザーが差分を確かめた（または自分でレビューして問題がない）うえで、`gh pr review <番号> -R <repo> --approve -b "<本文>"` で Approve する。自分の PR は Approve できない。
  - 本文は、変更の中身の言い直しではなく、影響範囲に問題がないことを書く:

    ```
    影響範囲を確認し、問題ないことを確かめました。
    - 変更: <何を何から何へ。例: @types/react を 19.3.3 から 19.3.4 へ>
    - 影響範囲: <どこに効くか。例: フロントエンドの型チェックだけ。実行時の挙動は変わらない>
    ```

- `.github/workflows/` の下を変える PR がベースより古い（`BEHIND`）なら、先に下の「workflow を変える PR」を見る。

## 1. 動かす

```sh
$S add    -R <owner/repo> [-m merge|squash|rebase] [-t 分] [-i 分] [-k] <PR番号>...  # 確かめて後ろに足す。runner がなければ起動する
$S status -R <owner/repo>            # runner、処理中の PR と経過時間、キュー、今回の結果、ログの末尾
$S wait   -R <owner/repo>            # runner が終わるまで待ち、今回の結果を出す
$S remove -R <owner/repo> <PR番号>... # キューから外す（処理中の PR は外せない）
$S stop   -R <owner/repo>            # runner を止める。処理中の PR はキューの先頭に戻る
$S start  -R <owner/repo> [...]      # 止まった後、残ったキューで再開する
```

- 頼まれたら `add` を実行する。runner（常駐するプロセス）は切り離して起動されるので、`add` はすぐ返る。
- 結果を待つ方法は、使っているツールに合わせる。
  - コマンドをバックグラウンドで実行して、終わったら通知を受けられる（Claude Code の `run_in_background` など）なら、`add` に続けて `wait` をバックグラウンドで実行し、終わった通知で結果を報告する。実行時間に上限があって `wait` が切れても runner は止まらない。`status` で様子を見て `wait` をかけ直す。
  - できなければ、ユーザーに「進捗は聞いてくれれば `status` で答える」と伝えて区切る。長く `wait` を前面で実行してユーザーを待たせない。
- 動いている途中で「#N も足して」と言われたら、`add` だけを実行する。
- オプションは runner を起動するときに決まる。動いている runner に違うオプションで `add` しても効かない（出力に、動いている runner のオプションが出る）。変えたいときは、処理中の PR が終わってから `stop` し、`start` で起動し直す。
  - `-m`: マージの方法（既定 `merge`）。`-t`: PR ごとの待ち時間の上限（分、既定 60）。
  - `-i`: キューが空になってから runner を終えるまでの待ち時間（分、既定 10）。この間の `add` は同じ runner が拾う。
  - `-k`: マージできない PR を外して、残りを続ける（GitHub の merge queue と同じ動き）。既定では、そこで止まる。ユーザーが「止めずに進めて」「通るものだけ」と言ったときに付ける。
- 管理者の権限で保護を飛ばすマージ（`--admin`）はしない。レビューの承認やチェックを飛ばさない。

## 2. 報告する

- 足したら、キューの中身（順番）と止まる条件を短く伝える。足さなかった PR があれば理由も伝える。
- 終わったら「今回の結果」を読み、マージした PR と、マージできなかった PR とその理由を報告する。
  - チェックの失敗で止まったら、`gh run view <run-id> -R <repo> --log-failed` で原因を調べて伝える。直すかはユーザーに聞く。
  - コンフリクトで止まったら、自分で解消せず、ぶつかっているファイルを示して相談する。
- マージでデプロイが動くリポジトリなら、そのことも一言添える。

## workflow を変える PR

`.github/workflows/` の下を変える PR は、`gh` のトークンに `workflow` scope がないと、update branch が `refusing to allow an OAuth App to create or update workflow` で失敗する。スクリプトはこのエラーを見つけたら、その PR で止まる（`-k` なら外す）。

- Renovate の PR なら、PR 本文の `<!-- rebase-check -->` のチェックボックスに印を入れ、Renovate に rebase させる。ユーザーに伝えてから行う（PR の本文を書き換えるため）。
  - 印を入れた直後は、head のコミットが古いまま `mergeStateStatus` だけが `BLOCKED` に変わることがある。状態ではなく、head のコミットが変わったこと（`gh pr view --json headRefOid`）で rebase を確かめてから `add` する。
- それ以外の PR は、`gh auth refresh -s workflow` で scope を足すか、画面で update branch を押すようユーザーに頼む。
