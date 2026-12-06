---
name: claude-implement
description: Claude Codeを実装担当として起動し、cleanなGitリポジトリを最小権限で編集させ、変更を独立検収する。必要なら複数の画像・PDFを参照させられる。ユーザーがこのスキルまたはClaudeへの実装委任を明示した場合に限って使う。質問やレビューの依頼からは起動しない。
---

# claude-implement — Claude Codeへ実装を委任する

このスキルは外部LLMへ書き込み権限を与える。質問系スキルとは安全境界が異なる。
ユーザーが実装の委任を明示したときだけ使い、質問やレビューから自動で起動しない。

## 手順

1. 対象は現在の作業ディレクトリのリポジトリ(ユーザーが作業中のプロジェクト)とし、Gitリポジトリのルートであることを確かめる。委任のためにリポジトリを新規作成しない。
2. `git status --porcelain=v1 --untracked-files=all` が空でなければ止まる。stash、reset、checkoutをしない(2回目以降は下記の継続委任を使う)。
3. 変更範囲、禁止範囲、受け入れ条件、テストを、UTF-8の一時仕様ファイル(リポジトリの外)に書く。認証情報や不要なファイルの内容を含めない。既定では、Claudeはシェルコマンド(テスト、ビルド、git)を実行できない前提で書く。テストは自分が実行する。
4. commit、push、PR、依存追加、破壊的操作を許可しない。
5. この `SKILL.md` のディレクトリ直下の `scripts/` を絶対パスへ解決し、同梱のhelperを単独コマンドで呼ぶ。現在の作業ディレクトリや共通の `$HOME/scripts` を前提にしない。

   ```powershell
   powershell -ExecutionPolicy Bypass -NoProfile -File "<解決したscripts>\claude-implement.ps1" -SpecFile "C:\absolute\spec.txt" -Repo "C:\absolute\repo"
   ```

   ```bash
   bash "<解決したscripts>/claude-implement.sh" --spec-file "/absolute/spec.txt" --repo "/absolute/repo"
   ```

   - 画像・PDFを参照させるとき: bashは `--attachment` を順序どおり反復する。PowerShellは絶対パスを1行1件で並べたUTF-8ファイルを `-AttachmentList` で渡す(単一なら `-Attachment`)。添付の内容はAnthropicへ送信される。
   - 既定のタイムアウトは600秒(`--timeout` / `-Timeout`)、課金上限は1.00 USD(`--max-budget-usd` / `-MaxBudgetUsd`)。
   - helperは実行前のsnapshotと実行後のcheckを自分で行う。`claude-verify` を別に呼ぶ必要はない。

6. helperの出力を次の順で確かめる。
   - `[CLAUDE_GIT_CONFIG_CHANGED]`(終了コード6): `.git/config`・`.git/config.worktree`・`.git/hooks` などが実行中に変わった。ここで止まる。gitコマンド、テスト、`--close-session` などへ進まず、変化したファイルを読むだけにしてユーザーへ報告する(gitを実行した時点で、書き換えられた設定やhookのコードが実行され得るため)。
   - `[CLAUDE_GIT_GUARD_FAILED]`(終了コード7): 記録に失敗したのでClaudeは起動していない。原因を報告する。
   - `[CLAUDE_VERIFY_VIOLATION]`: HEAD・ブランチ・保護対象の変更。最優先で報告する。
   - `[CLAUDE_VERIFY_CUSTOMIZATION] <path>`: エージェント向けの設定や指示のファイル(`.claude/`、`.agents/`、`.codex/`、`.gemini/`、`.github/workflows/`、`CLAUDE.md`、`AGENTS.md`、`GEMINI.md`、`.mcp.json`)が変更された。依頼がそれを求めていた場合を除き、内容を読んでユーザーへ報告し、ユーザーの承認なしに次の委任(継続委任の次のラウンドを含む)へ進まない。これらは、次に自分や他のエージェントがこのリポジトリで起動したときに効く。
   - `[CLAUDE_DENIED_ACTIONS] tool=... input=...`: Claudeが試みて、非対話実行のため自動で拒否された操作。回答があっても併記して報告する。
   - `[CLAUDE_IMPLEMENT_ERROR]` / `[CLAUDE_WRAPPER_ERROR]`: 失敗。Claudeの回答として扱わない。
7. 成功の申告を信用しない。`git status --short`、`git diff --stat`、`git diff` を自分で読み、受け入れテストを自分で実行する。Claudeの `### Verification Plan` は提案にすぎない。差分を読んでから、実行するテストを自分で選ぶ。
8. 依頼外の変更、秘密情報、生成物、依存追加、テストの弱体化、上記の設定ファイルの変更を調べ、変更ファイル、テスト結果、残課題(opt-inを使ったときは、使ったオプションと許可したコマンドも)を報告する。問題があっても無断で変更を破棄しない。ロールバックは候補を示すだけにする。
9. 自分が作った一時ファイル(仕様、添付リスト、許可リスト)だけを削除する。

## 権限の範囲(Claude Code 2.1.337で実測)

helperは同梱のwrapperを通じて、`--safe-mode --restricted --permission-prompts none --permission-mode acceptEdits` と、wrapperが作る一時settingsでClaude Codeを起動する。

- ユーザーとプロジェクトの設定ファイル(`~/.claude/settings.json`、リポジトリの `.claude/settings.json` など)の許可リストは持ち込まれない。リポジトリの `CLAUDE.md`、hooks、MCP、skillsも読み込まれない。
- リポジトリ内のファイルの作成と編集は通る。リポジトリの外の読み書き、`.git/hooks` などGitの制御ファイル、`.claude/settings.json`、`.mcp.json` への書き込みは拒否される。
- `.env`、`.env.*`、`*.pem`、`*.key`、`*.p12`、`*.pfx` は、読み取りも編集も拒否される(一時settingsのdeny)。
- 使えるツールは Read / Edit / Write / Glob / Grep だけ。シェルコマンド、Web、サブエージェントは使えない。
- これはClaude Codeの権限判定によるもので、OSレベルのsandboxではない。

## 保護対象の編集を承認する(`--allow`)

保護対象(`.env` / `.env.*` / `*.pem` / `*.key` / `*.p12` / `*.pfx` / `.git/config` / `.git/config.worktree` / `.git/hooks/*` / `.git/refs/*` / `.git/packed-refs` / `.git/info/exclude`)の変更は、checkで違反になる。`.env.example` のように編集が必要な場合は、実行前にユーザーの明示承認を得て、exact pathを渡す。`*` のような過大な指定はしない。

- bash: `--allow .env.example`(複数は反復)
- PowerShell: `-Allow ".env.example,.env.sample"`(複数はcomma区切りの1引数。値にcommaを含むパスは非対応)

`--allow` を1件でも渡すと、秘密情報の読み取りを止めるdenyが、その実行に限って全て外れる(承認したファイルを編集できるようにするため。パターン単位では外せない)。本物の `.env` や鍵があるリポジトリでは、その点をユーザーに伝えてから使う。

snapshotは次の場合にfail closedで拒否される: (a) submoduleを含む(`.gitmodules` または `.git/modules/*`)、(b) リポジトリの外を指すsymlink / reparse pointがある。

## 継続委任(テストが失敗したとき)

毎ラウンド、手順6〜8の検査を通ってから次へ進む。

1. 1回目から `--session <リポジトリ外のパス>`(PowerShellは `-Session`)を付けて実行する。
2. テストが失敗したら、失敗ログの要点(コマンドと終了コード、失敗したテスト名、例外の型・ファイル・行番号、期待値と実際の値、修正を許可するファイル。成功ログ、ライブラリ内部のトレース、ANSI制御文字、新しい要件は含めない)と「この失敗だけを直す」旨を書いた新しい仕様ファイルで、同じ `--session` を付けて再実行する。
3. helperは、working treeの変更がセッションの記録の範囲内かを確かめ、範囲外なら一覧を出して止まる。自分のテスト実行の副産物(`__pycache__` など)が原因なら、一覧を確かめて `--adopt-changes`(`-AdoptChanges`)で取り込む。それ以外は取り込まず、stashやresetもせずに報告する。
4. 反復は3回まで。終わったら `--session <path> --close-session`(`-CloseSession`)で削除する。

実行中は `<session>.lock` で並行実行を拒否する。異常終了で残ったlockは、プロセスが止まっていることを確かめて手動で削除する。セッションファイルは手で編集しない(整合性の検査で拒否される)。`--session` なしは単発の実行。bash版で始めたセッションをPowerShell版で続けること(その逆も)はできない。同じhelperで続ける。

## コマンド実行のopt-in(既定では使わない)

- 使う条件: ユーザーがその依頼で、Claudeにコマンドを実行させることを明示的に指示したときだけ。「テストが通るまで直させて」のような依頼だけでは使わない(既定どおり、自分がテストを回して継続委任する)。自分の判断で足さない。許可すべきコマンドが分からないときは、`--allow-all-commands` に切り替えず、ユーザーに確かめる。
- オプション(各1回まで。併用は可):
  - `--allow-command "<1件>"`(`-AllowCommand`): そのコマンドだけを許可する。照合は完全一致(2.1.337で、引数を足したもの、`;`・`&&` でつないだものが拒否されることを実測)。
  - `--allow-command-file <path>`(`-AllowCommandFile`): 複数のとき。UTF-8で1行1コマンド。リポジトリの外に作り、実行後に削除する。PowerShell版では、引用符を含むコマンドもこちらで渡す。
  - `--allow-all-commands`(`-AllowAllCommands`): Bashの全コマンドを許可する。ユーザーがこれを明示したときだけ使う。
  - 拒否される入力: 空、前後の空白、制御文字・不可視の書式文字、`*`、`(`、`)`、`regex:` で始まるもの。1件はUTF-8で1000バイトまで、合計10件まで。
- 環境変数の鍵: 呼び出しのたびに、コマンドの前に `CLAUDE_ALLOW_DANGEROUS=1` を付ける。常時設定しない。
  - bashから: `CLAUDE_ALLOW_DANGEROUS=1 bash "<解決したscripts>/claude-implement.sh" ...`
  - PowerShellから: `try { $env:CLAUDE_ALLOW_DANGEROUS='1'; powershell -ExecutionPolicy Bypass -NoProfile -File "<解決したscripts>\claude-implement.ps1" ... } finally { Remove-Item Env:CLAUDE_ALLOW_DANGEROUS -ErrorAction SilentlyContinue }`
- opt-inを使うとBashツール自体が有効になる。許可リストに無くても、`echo` や `git status` のような読み取り系のコマンドと、`echo x > file` のようなファイル操作は実行された(2.1.337で実測)。許可したコマンドはClaudeが書いたコードを実行し得るので、許可リストは閉じ込めにならない。ネットワークも止まらない。
- 仕様ファイルには、許可したコマンドを何のために実行させるかを書く。「コマンドを実行しない」とは書かない。
- 継続委任では、opt-inを毎回指定する(セッションには保存されない)。
- opt-inを使っても、独立検収(差分を読み、自分でテストを実行する)は省かない。Claudeがテストを実行したという報告は根拠にしない。検収報告に、使ったオプションと許可したコマンドを書く。

## 非ASCII path(日本語など)の扱い

Windowsで `powershell -File claude-implement.ps1 -Repo <非ASCIIパス>` をbashなどのUTF-8 shell経由で呼ぶと、引数の境界でpathがCP932として化ける。回避策として、pathをUTF-8で書いたASCII名の一時ファイルを `-RepoFile` / `--repo-file` で渡す。`-Repo` と `-RepoFile` は排他。

```powershell
[IO.File]::WriteAllText("$env:TEMP\claude-repo.txt", "C:\Users\ユーザー\プロジェクト", (New-Object Text.UTF8Encoding($false)))
powershell -File claude-implement.ps1 -SpecFile spec.txt -RepoFile "$env:TEMP\claude-repo.txt"
```

```bash
printf '%s' "/path/to/日本語/repo" > /tmp/claude-repo.txt
bash claude-implement.sh --spec-file spec.txt --repo-file /tmp/claude-repo.txt
```

## 呼び出し元のサンドボックス

helperはClaude Codeを子プロセスとして起動する。Claude Codeはネットワークと `~/.claude/` への読み書きを必要とし、helperもOSの一時ディレクトリへファイルを書く。呼び出し元がコマンドをOSのサンドボックスの中で実行していて、これらを許可していない場合、起動や認証が失敗し得る。その場合は、サンドボックスの外での実行をユーザーに求める。
