# skills

[Agent Skills](https://agentskills.io/specification) 形式のスキル集です。

| スキル | 内容 |
|---|---|
| [merge-train](skills/merge-train/) | PR を順に update branch・CI 待ち・マージする |

## インストール

Claude Code:

```sh
claude plugin marketplace add tatsuyayamauchi/skills
claude plugin install tatsuyayamauchi@tatsuyayamauchi-skills
```

Codex などほかのエージェントは、`skills/<name>/` を各ツールのスキルの置き場（Codex なら `~/.agents/skills/`）にコピーするか、シンボリックリンクを張ってください。

## ライセンス

[MIT](LICENSE)
