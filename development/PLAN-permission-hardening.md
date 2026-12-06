# 作業方針: 権限設計の強化と機能の追加(add_antigravitycli との差分解消)

2026-12-06 作成。`../add_antigravitycli` との比較で見つかった不足を、Claude Code CLI の機能に合わせて実装する。
この文書は実装担当(サブエージェント)への仕様書を兼ねる。

## 1. 実測した前提(Claude Code 2.1.337、Windows 11、モデル haiku、使い捨てリポジトリ)

| 確かめたこと | 結果 |
|---|---|
| 現行の implement の引数(`--safe-mode --tools Read,Edit,Write,Glob,Grep --permission-mode dontAsk`) | Edit / Write が全て拒否される。終了コード 0、`subtype=success`。つまり現行の `claude-implement` は編集できないのに成功に見える |
| `--safe-mode --restricted --permission-prompts none --permission-mode acceptEdits` + 同じ tools | リポジトリ内の編集・新規作成は通る。`.git/hooks/*`、`.claude/settings.json`、`.mcp.json` への書き込みは拒否。`AGENTS.md` の作成は通る。リポジトリ外の Read / Write は拒否。`.env` の Read と Edit は通る |
| `--settings <file>` の `permissions.deny` に `Read(**/.env)` など | `--restricted` の下でも効く。対象の Read は拒否、Grep の結果からも除外、Glob の一覧にも出ない、Edit も拒否 |
| `--settings <file>` の `permissions.allow` に `Bash(python t.py)`、tools に Bash を追加 | 完全一致の `python t.py` だけ実行される。引数を足したもの、`;`・`&&` でつないだもの、別コマンドは拒否 |
| tools に Bash を足し、allow なし | `python ...` は拒否。ただし `echo`、`git status --short`、`echo x > file` は allow なしで実行された(読み取り系と、acceptEdits が認めるファイル操作) |
| `--output-format json` / `stream-json --verbose` | `result` イベントに `permission_denials`(tool_name, tool_input)、`is_error`、`subtype`、`terminal_reason`、`session_id`、`total_cost_usd`。stream は `system`(init)→`assistant`→`result` |
| `--max-budget-usd` 超過 | 終了コード 1、`subtype=error_max_budget_usd`、`terminal_reason=budget_exhausted`、`result` は空 |
| モデルの自己申告 | 拒否された書き込みを「OK」と報告した例があった(`permission_denials` と git status が正) |

`--restricted` は `bypassPermissions` を拒否する(help の記述)。そのため「承認を全て外す」opt-in は作らず、「Bash の全コマンドを許可」に留める。

## 2. 設計方針

1. **設定の持ち込みを断つ**: 全ての呼び出しに `--safe-mode --restricted --permission-prompts none` と、wrapper 所有の一時 settings(`--settings`)を付ける。`permissions.allow` は既定で空。
2. **秘密情報の読み取りを deny で止める**: 一時 settings の `permissions.deny` に保護対象パターンの `Read(...)` を入れる(既定で有効)。
3. **拒否を可視化する**: stream-json を解析し、`permission_denials` を `[CLAUDE_DENIED_ACTIONS]` で出す。自己申告を根拠にしない。
4. **書き込みは implement helper 経由だけ**: wrapper の `accept-edits` は明示オプション。ask 系 SKILL は使わない。
5. **git を呼ぶ前に Git 制御ファイルを比べる**(git guard)。
6. **既定は変えず、危険な機能は opt-in + 環境変数の鍵**。
7. PowerShell 5.1 と bash の両対応、外部依存の必須化なし(bash の JSON 解析は python3 / python / node のいずれか。無ければ text 出力へ戻して警告)。

## 3. インターフェース仕様

### 3.1 claude-wrapper(.sh / .ps1)

既存オプションは維持。追加・変更:

| bash | PowerShell | 内容 |
|---|---|---|
| `--agent-mode default\|accept-edits` | `-AgentMode` | 既定 `default`。`accept-edits` は `--workdir` 必須。tools は `Read,Edit,Write,Glob,Grep`、`--permission-mode acceptEdits` |
| `--read-repo <path>` | `-ReadRepo` | リポジトリを直接読ませる。path は Git の toplevel であること。cwd をそこにし、tools は `Read,Glob,Grep`。`--workdir`、`accept-edits` と排他 |
| `--no-secret-deny` | `-NoSecretDeny` | 一時 settings の deny を空にする(implement の `--allow` 用) |
| `--allow-command <cmd>` | `-AllowCommand` | 1 回まで。`accept-edits` でのみ有効 |
| `--allow-command-file <path>` | `-AllowCommandFile` | 1 回まで。UTF-8、1 行 1 コマンド、空行と空白だけの行は無視、BOM・CRLF 可 |
| `--allow-all-commands` | `-AllowAllCommands` | Bash の全コマンドを許可(allow に `Bash`) |
| `--validate-exec-opt-in-only` | `-ValidateExecOptInOnly` | opt-in の鍵と入力だけを検証して終了(何も作らない)。helper 用 |

- claude への引数(全モード共通): `-p --output-format stream-json --verbose --safe-mode --restricted --permission-prompts none --no-session-persistence --max-budget-usd <N> --settings <一時settings> --tools <list>`。必要に応じて `--permission-mode acceptEdits`、`--add-dir <media>`、`--model`。
- tools: default は `""`(添付があれば `Read`)。read-repo は `Read,Glob,Grep`。accept-edits は `Read,Edit,Write,Glob,Grep`、opt-in があれば `,Bash` を足す。
- 一時 settings: 作業ディレクトリの外(OS の一時ディレクトリ)に作り、終了時に削除。内容は `{"permissions":{"allow":[...],"deny":[...]}}`。
  - deny(既定): `Read(**/.env)` `Read(**/.env.*)` `Read(**/*.pem)` `Read(**/*.key)` `Read(**/*.p12)` `Read(**/*.pfx)`。
  - allow: opt-in のコマンドごとに `Bash(<cmd>)`。`--allow-all-commands` なら `Bash`。JSON として正しくエスケープする。
- opt-in の検証(違反は終了コード 1、claude を起動しない、一時ファイルを残さない):
  - 環境変数 `CLAUDE_ALLOW_DANGEROUS` が厳密に `1` であること。opt-in のオプションが無ければこの変数を見ない。
  - `accept-edits` 以外では拒否(`--validate-exec-opt-in-only` のときはモードを問わない)。`--set-model` / `--show-model` と併用不可。
  - コマンドの拒否条件: 空、前後の空白(全角空白など Unicode の空白を含む)、制御文字、不可視の書式文字(U+200B〜U+200F、U+202A〜U+202E、U+2060〜U+2064、U+FEFF など)、`*`、`(`、`)`、先頭が `regex:`(大文字小文字を区別しない)、1 件が UTF-8 で 1000 バイト超、合計 11 件以上。
  - claude を起動する子プロセスの環境から `CLAUDE_ALLOW_DANGEROUS` を除く。
- 添付: default では従来どおり `--workdir` と併用不可。`accept-edits` と `read-repo` では併用可(media の一時ディレクトリを `--add-dir`)。
- read-repo の前後比較: 実行前後で `git rev-parse HEAD`、`git -c core.excludesFile= status --porcelain=v1 --untracked-files=all --ignored`、`git diff HEAD --binary` を比べる。違えば、回答を出した後に stdout へ `[CLAUDE_REPO_CHANGED] <何が変わったか>` を出して終了コード 5。失敗で終わったときも比べる。
- 出力の扱い:
  - stdout: assistant の text ブロックを到着順に出す(ブロックごとに改行で終える)。text を 1 つも受け取らず `result.result` に本文があればそれを出す。
  - stderr: 起動時に `CLAUDE: mode=<default|read-repo|accept-edits> workdir=<path> tools=<list> allow_commands=<n> allow_all=<0|1> secret_deny=<0|1>`。`CLAUDE: session_id=<id>`。tool_use ごとに `CLAUDE: tool=<name> <入力の要約 200 文字まで、改行は空白へ>`。result で `CLAUDE: cost_usd=<n> turns=<n> terminal_reason=<s>`。
  - `permission_denials` があれば、本文の後に stdout へ 1 件 1 行で `[CLAUDE_DENIED_ACTIONS] tool=<name> input=<compact JSON、300 文字まで>`。
  - 終了コード: 0 成功 / 1 wrapper・入力の誤り、本文が空 / 2 タイムアウト(受け取った本文は先に出す) / 3 `is_error` が真の result(メッセージに `subtype` と `terminal_reason`。`error_max_budget_usd` は「--max-budget-usd <N> を使い切った」と書く)、または result 無しで claude が 0 以外で終了 / 5 read-repo で変化を検出。
  - 本文が空で拒否があるとき: `[CLAUDE_WRAPPER_ERROR] Claude produced no response because tool permissions were denied in headless mode.`(終了コード 1)。
  - 失敗は従来どおり stdout の `[CLAUDE_WRAPPER_ERROR] ...` と stderr の `Error: ...`。
- bash の JSON 解析: `python3` → `python` → `node` の順に、実際に動くものを使う。環境変数 `CLAUDE_WRAPPER_JSON_TOOL`(`python3` / `python` / `node` / `none`)で指定可。どれも無ければ `--output-format text` に戻し、stderr に警告(拒否検知は無効)。python の出力は `sys.stdout.buffer` へ UTF-8 で書く(Windows の cp932 で落ちるため)。
- タイムアウト: bash は `timeout -k 10 --foreground <N>s`(`gtimeout` も同じ)。ps1 は従来どおり `taskkill /T /F`。
- 設定ファイル: 環境変数 `CLAUDE_WRAPPER_CONFIG` があればそのパスを使う(従来の解決より優先)。

### 3.2 claude-verify(.sh / .ps1)

- status の取得に `-c core.excludesFile=` を付ける。
- 保護対象に追加(`.git/...` の名前で報告。`--git-path` / common dir で実パスを解決): `config.worktree`、`refs/` 配下の全ファイル、`packed-refs`、`info/exclude`。snapshot の version は 2 に上げ、version 1 の snapshot は拒否する。
- check で、変更された(git status に出る)パスのうちカスタマイズ用のものを、違反ではなく警告として 1 件 1 行で出す: `[CLAUDE_VERIFY_CUSTOMIZATION] <path>`。終了コードには影響しない。対象(どの階層でも):
  - ディレクトリ: `.claude/` `.agents/` `.agent/` `_agents/` `_agent/` `.codex/` `.gemini/` `.github/workflows/` の配下
  - ファイル名: `CLAUDE.md` `CLAUDE.local.md` `AGENTS.md` `GEMINI.md` `.mcp.json`
- それ以外(submodule・外向き symlink の fail-closed、`--allow` の exact path、`--repo-file`)は維持。

### 3.3 claude-implement(.sh / .ps1)

claude を直接起動せず、同じディレクトリの `claude-wrapper` を `--agent-mode accept-edits --workdir <root>` で呼ぶ。

| bash | PowerShell | 内容 |
|---|---|---|
| `--spec-file` `--repo` `--repo-file` `--model` `--timeout` `--max-budget-usd` `--allow` | 同じ | 従来どおり |
| `--attachment`(反復可) / `--attachment-list` | `-Attachment` / `-AttachmentList` | wrapper へ渡す |
| `--session <リポジトリ外のパス>` | `-Session` | 継続委任 |
| `--close-session` | `-CloseSession` | セッションを閉じる(`--spec-file` と併用不可) |
| `--adopt-changes` | `-AdoptChanges` | 継続時、セッションの範囲外の変更を取り込む |
| `--allow-command` / `--allow-command-file` / `--allow-all-commands` | 同じ形 | wrapper へ渡す。`--close-session` と併用不可 |

- 手順: opt-in の事前検証(wrapper の `--validate-exec-opt-in-only`。`--allow-command-file` は private な一時コピーを 1 回だけ作り、検証と実行の両方でそのコピーを使う)→ リポジトリの解決 → セッションと lock → 初回は clean の確認と snapshot、継続時はセッションの整合性検査と範囲外変更の検査 → 指示ファイルの作成(`claude-implement-safety.txt` + opt-in の追記 + 仕様)→ git guard の記録 → wrapper → git guard の比較 → verify check(`--allow` を渡す)→ セッションの更新 → 終了コード。
- git guard、セッション(形式、整合性検査、lock、`owned` の扱い、終了コードの優先順位)は `../add_antigravitycli/scripts/antigravity-implement.sh` / `.ps1` の実装を移植する(同じ作者・MIT)。名前だけ変える:
  - `[CLAUDE_GIT_CONFIG_CHANGED]`(終了コード 6)、`[CLAUDE_GIT_GUARD_FAILED]`(終了コード 7)、`[CLAUDE_SESSION] ...`、stderr の `CLAUDE: git guard: ...` / `CLAUDE: owned=...` / `CLAUDE: adopted=...`。
  - セッション書き込みの失敗は終了コード 4。
- `--allow` が 1 件でもあれば、wrapper へ `--no-secret-deny` を渡す(承認済みの保護対象を編集できるようにするため)。stderr にその旨を 1 行出す。
- 安全制約は `claude-implement-safety.txt`(スクリプトと同じディレクトリ)から読む。opt-in があるときは、許可したコマンド(または全コマンドが許可されていること)と、ほかの禁止事項が変わらないことを追記する。
- 失敗は従来どおり stdout の `[CLAUDE_IMPLEMENT_ERROR] ...`。wrapper の出力はそのまま流す。

### 3.4 配布まわり

- bundle の構成(`.agents/skills/<skill>/scripts/`):
  - `ask-claude` / `set-claude-model` / `list-claude-models`: `claude-wrapper.sh` `.ps1`
  - `ask-claude-with-context`: 上に加えて `collect-context.sh` `.ps1`(このスキル固有。正本は bundle 内)
  - `claude-implement`: `claude-implement.sh` `.ps1`、`claude-verify.sh` `.ps1`、`claude-wrapper.sh` `.ps1`、`claude-implement-safety.txt`
- `tools/sync-skill-scripts.sh` / `.ps1`: `scripts/` の正本を bundle へコピー。`--check` / `-Check` は差分があれば終了コード 1。
- installer: `install-for-codex`(既定 `~/.agents`)、`install-for-gemini`(既定 `~/.gemini`)、`install-for-antigravity`(既定 `~/.gemini/antigravity-cli`)。管理対象の 5 skill だけを retire-then-promote で更新し、失敗時は skill 単位で旧版へ戻す。配置ルートは bash の第 1 引数、ps1 の `-DestinationRoot` で上書き。

## 4. 見送るもの

- 画像生成物の取り込み: Claude Code に画像生成が無い。
- 承認を全て外す opt-in: `--restricted` と両立しない。`--allow-all-commands` で代える。
- `.claude/skills/` 向けの配布コピー: 本スキルのホストは Codex / Gemini / Antigravity。

## 5. 作業の分担と順序

1. (並行)wrapper と fake CLI・test-wrapper / verify と test-verify / installer・sync tool・SECURITY.md・issue テンプレート
2. implement と test-implement(1 の wrapper・verify に依存)
3. SKILL.md、README、WORK_LOG の更新、bundle の同期、全テスト、実 CLI の代表 E2E、レビュー

## 6. 実装上の注意

- `.ps1` は ASCII のみで書く(Windows PowerShell 5.1 は BOM なし UTF-8 の非 ASCII を誤読する)。
- bash 版は Git for Windows の bash(MSYS)でも動かす。実 symlink を作れない環境ではテストを SKIP する既存の流儀に合わせる。
- テストは fake CLI(`scripts/tests/fake-claude.*`)で行い、実 CLI を呼ばない。
- 黙って size cap を入れない。型が変わる fallback を入れない。
