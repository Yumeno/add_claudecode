---
name: ask-claude
description: 設計判断、不具合の調査、プログラミングの質問について、Claude Code(Anthropicの `claude` CLI)にセカンドオピニオンを求める。ユーザーが「Claudeにも聞いて」「ask Claude」のようにClaudeへの質問を明示した場合、またはこのスキルを名前で呼んだ場合に使う。ファイルの内容やdiffは添えない(コードレビューや監査には ask-claude-with-context を使う)。
---

# ask-claude — Claude Code にセカンドオピニオンを求める

ユーザーの質問を Claude Code に送り、回答を示す。質問の内容はAnthropicへ送信される。

## 手順

1. この `SKILL.md` のディレクトリ直下の `scripts/` を絶対パスへ解決する。現在の作業ディレクトリを前提にしない。

2. 同梱のwrapperを絶対パスで呼ぶ。質問はstdinで渡されるので、コマンドラインの長さの制限を受けない。

   ```bash
   bash "<解決したscripts>/claude-wrapper.sh" --prompt "<ユーザーの質問>"
   ```
   ```powershell
   powershell -ExecutionPolicy Bypass -NoProfile -File "<解決したscripts>\claude-wrapper.ps1" -Prompt "<ユーザーの質問>"
   ```

   主なオプション:
   - `--prompt` / `-Prompt`: 質問本文。日本語などを含み、PowerShell版をbashなどから呼ぶときは、UTF-8のファイルを `--prompt-file` / `-PromptFile` で渡す(引数がCP932として化けるのを避ける)
   - `--model` / `-Model`: 例 `sonnet`、`opus`
   - `--timeout` / `-Timeout`: 秒(既定 180)
   - `--max-budget-usd` / `-MaxBudgetUsd`: 課金上限(既定 0.25)

3. 出力に `[CLAUDE_WRAPPER_ERROR]` で始まる行があれば、Claudeの回答として扱わず、wrapperの失敗として示す。成功したときだけ次の形式で示す。

   ```
   ## Claude Code のセカンドオピニオン

   > <ユーザーの質問>

   <Claude Code の回答>

   ---
   *via Claude Code CLI*
   ```

4. 必要に応じて、自分の見解と比べたコメントを添える。

## 権限の範囲

wrapperは `--safe-mode --restricted --permission-prompts none` と、wrapperが作る一時settings(許可リストは空)で、空の一時ディレクトリからClaude Codeを起動する。ツールは無く、ユーザーやプロジェクトの設定、`CLAUDE.md`、hooks、MCPは持ち込まれない。

## エラー対応

- 終了コード2: タイムアウト。途中までの回答があれば先に出ている。`--timeout 300` などで延ばして再試行を提案する。
- 終了コード3: Claude Code側のエラー。メッセージに課金上限の超過(`error_max_budget_usd`)とあれば、`--max-budget-usd` を上げるかをユーザーに確かめる。認証のエラーなら `claude login` を案内する。
- `claude: command not found`: インストール手順を案内する。
- 呼び出し元がコマンドをOSのサンドボックスの中で実行していると、ネットワークや `~/.claude/` への読み書きが塞がれて、起動や認証が失敗し得る。その場合は、サンドボックスの外での実行をユーザーに求める。

## 前提条件

- Claude Code CLI(2.1.337で動作確認。`--restricted` と `--permission-prompts` を持たない版では動かない)がPATHにあり、認証済み(`claude login` または `ANTHROPIC_API_KEY`)
